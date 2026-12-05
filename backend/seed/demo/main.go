// Command demo seeds the REAL production project with a small, self-contained
// set of demo accounts, shifts, memberships and verification records, so an
// App Store / Beta App reviewer (and anyone doing a walkthrough) can sign in
// and immediately see a populated app rather than empty screens. One
// practitioner is fully onboarded — every published training module completed
// and every vetting check signed off — so the end-to-end "ready to work"
// state is visible without clicking through the flows.
//
// This is deliberately separate from ../main.go, which targets the emulators
// and uses example.com addresses and "password123". Everything created here is
// prefixed "demo-" so it is trivially identifiable and removable — see the
// -delete flag.
//
// Usage (writes to production — read the plan it prints before confirming):
//
//	gcloud auth application-default login    # one-time, needs Firebase admin rights
//	cd backend/seed && go run ./demo -project kvision-503115
//	cd backend/seed && go run ./demo -project kvision-503115 -delete   # clean up
//
// The password comes from DEMO_PASSWORD if set, otherwise the default below.
// Whatever it ends up being is what you give Apple in App Store Connect's
// "App Review Information → Sign-in required" section.
package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"math"
	"os"
	"sort"
	"strings"
	"time"

	"cloud.google.com/go/firestore"
	firebase "firebase.google.com/go/v4"
	firebaseauth "firebase.google.com/go/v4/auth"
	"google.golang.org/api/iterator"
	"google.golang.org/genproto/googleapis/type/latlng"
)

const defaultPassword = "BridgeFlexDemo2026!"

// Manchester city centre — the nursery, the staff member and the shifts all sit
// close together so the geo-matching in matchNewShift actually pairs them.
const (
	latManchester = 53.4808
	lngManchester = -2.2426
)

type demoUser struct {
	UID     string
	Email   string
	Role    string // nursery | staff | admin (admin is a claim, not a marketplace role)
	Name    string
	IsAdmin bool
	Profile map[string]any

	// Lat/Lng place the account on the map. Zero means central Manchester.
	Lat, Lng float64

	// Plan is the membership a nursery demo account starts on. Empty means
	// the account is left on whatever subscription it already has.
	PlanID   string
	PlanName string

	// TrainingAllCourses marks a practitioner who has completed every
	// published training module, and VettingComplete one whose identity, DBS
	// and right-to-work checks have all been signed off by a verifier.
	TrainingAllCourses bool
	VettingComplete    bool
}

func main() {
	projectID := flag.String("project", "kvision-503115", "Firebase project ID to write to")
	del := flag.Bool("delete", false, "remove everything this tool created instead of creating it")
	flag.Parse()

	if os.Getenv("FIRESTORE_EMULATOR_HOST") != "" || os.Getenv("FIREBASE_AUTH_EMULATOR_HOST") != "" {
		log.Fatal("emulator env vars are set — unset them, or use ../main.go for emulator seeding")
	}

	password := os.Getenv("DEMO_PASSWORD")
	if password == "" {
		password = defaultPassword
	}

	ctx := context.Background()
	app, err := firebase.NewApp(ctx, &firebase.Config{ProjectID: *projectID})
	if err != nil {
		log.Fatalf("firebase.NewApp: %v (did you run `gcloud auth application-default login`?)", err)
	}
	authClient, err := app.Auth(ctx)
	if err != nil {
		log.Fatalf("app.Auth: %v", err)
	}
	db, err := app.Firestore(ctx)
	if err != nil {
		log.Fatalf("app.Firestore: %v", err)
	}
	defer db.Close()

	users := demoUsers()

	if *del {
		if err := deleteAll(ctx, authClient, db, users); err != nil {
			log.Fatalf("delete: %v", err)
		}
		fmt.Println("\nremoved all demo accounts, shifts, memberships, training progress, vetting records, documents, chat sessions and notifications")
		return
	}

	fmt.Printf("seeding demo data into project %s\n\n", *projectID)

	for _, u := range users {
		if err := seedUser(ctx, authClient, db, u, password); err != nil {
			log.Fatalf("seed %s: %v", u.UID, err)
		}
		label := u.Role
		if u.IsAdmin {
			label += " (+admin claim)"
		}
		fmt.Printf("  user   %-22s %-28s %s\n", u.UID, u.Email, label)
	}

	if err := seedSubscriptions(ctx, db, users); err != nil {
		log.Fatalf("seed subscriptions: %v", err)
	}
	if err := seedTraining(ctx, db, users); err != nil {
		log.Fatalf("seed training: %v", err)
	}
	if err := seedVetting(ctx, db, users); err != nil {
		log.Fatalf("seed vetting: %v", err)
	}

	if err := seedShifts(ctx, db); err != nil {
		log.Fatalf("seed shifts: %v", err)
	}
	if err := seedCommunication(ctx, db); err != nil {
		log.Fatalf("seed communication: %v", err)
	}
	if err := seedInvoices(ctx, db); err != nil {
		log.Fatalf("seed invoices: %v", err)
	}
	if err := seedRating(ctx, db); err != nil {
		log.Fatalf("seed rating: %v", err)
	}

	fmt.Printf("\nAll demo accounts share this password: %s\n", password)
	fmt.Println("\nGive these to Apple under App Store Connect → App Review Information:")
	for _, u := range users {
		note := ""
		switch {
		case u.TrainingAllCourses:
			note = "  (all courses + checks complete)"
		case u.IsAdmin:
			note = "  (admin claim)"
		}
		fmt.Printf("  %-8s %s%s\n", u.Role, u.Email, note)
	}
	fmt.Println("\nRe-runnable: existing accounts are updated, not duplicated.")
}

func demoUsers() []demoUser {
	// Gmail "+" addressing: real, deliverable inboxes (so password reset works)
	// that are still obviously demo accounts.
	approvedOn := time.Now().AddDate(0, 0, -90)
	return []demoUser{
		{
			UID: "demo-nursery-sunnydale", Email: "afrilexkenya+demo.nursery@gmail.com",
			Role: "nursery", Name: "Sunnydale Day Nursery",
			PlanID: "standard", PlanName: "Standard Subscription",
			Profile: map[string]any{
				"description":           "A warm, Ofsted-rated day nursery in central Manchester caring for children from 3 months to 5 years.",
				"shortDescription":      "Ofsted-rated day nursery in central Manchester.",
				"phone":                 "+441611234567",
				"email":                 "hello@sunnydale-demo.co.uk",
				"address":               "42 Oxford Road, Manchester",
				"postcode":              "M1 5QA",
				"city":                  "Manchester",
				"registeredCompanyName": "Sunnydale Childcare Ltd",
				"companyNumber":         "09876543",
				"billingEmail":          "accounts@sunnydale-demo.co.uk",
				"billingContactPerson":  "Ruth Bennett",
				"billingAddress":        "42 Oxford Road, Manchester M1 5QA",
				"ofstedRegNumber":       "EY123456",
				"ofstedRating":          "good",
				"nurseryType":           "private",
				"yearEstablished":       int64(2014),
				"openingHours":          "Mon–Fri, 07:30–18:00",
				"website":               "https://example.com",
				"facilities":            []string{"Outdoor garden", "Sensory room", "On-site kitchen", "Baby room"},
				"identityVerified":      true,
				"ofstedVerified":        true,
				"nurseryApprovalStatus": "approved",
				"activationDate":        approvedOn,
				"locationCount":         int64(1),
			},
		},
		{
			UID: "demo-nursery-oakwood", Email: "afrilexkenya+demo.nursery2@gmail.com",
			Role: "nursery", Name: "Oakwood Montessori",
			PlanID: "premium", PlanName: "Premium Subscription",
			Lat: 53.4407, Lng: -2.2790, // Chorlton
			Profile: map[string]any{
				"description":           "A Montessori-inspired nursery in Chorlton with large gardens and a forest-school afternoon programme.",
				"shortDescription":      "Montessori nursery with forest school in Chorlton.",
				"phone":                 "+441614567890",
				"email":                 "hello@oakwood-demo.co.uk",
				"address":               "18 Beech Road, Chorlton, Manchester",
				"postcode":              "M21 9EQ",
				"city":                  "Manchester",
				"registeredCompanyName": "Oakwood Montessori Ltd",
				"companyNumber":         "11223344",
				"billingEmail":          "accounts@oakwood-demo.co.uk",
				"billingContactPerson":  "Daniel Okafor",
				"billingAddress":        "18 Beech Road, Chorlton, Manchester M21 9EQ",
				"ofstedRegNumber":       "EY654321",
				"ofstedRating":          "outstanding",
				"nurseryType":           "private",
				"yearEstablished":       int64(2009),
				"openingHours":          "Mon–Fri, 07:00–18:30",
				"website":               "https://example.org",
				"facilities":            []string{"Forest school", "Large garden", "Parent parking", "Pre-school room"},
				"identityVerified":      true,
				"ofstedVerified":        true,
				"nurseryApprovalStatus": "approved",
				"activationDate":        approvedOn,
				"locationCount":         int64(2),
			},
		},
		{
			UID: "staff-jane", Email: "jane@example.com",
			Role: "staff", Name: "Jane Doe",
			Profile: map[string]any{
				"dbsStatus":           "verified",
				"phone":               "+447700900123",
				"city":                "Manchester",
				"age":                 int64(28),
				"yearsExperience":     int64(5),
				"qualificationLevel":  "level_3",
				"bio":                 "Level 3 qualified practitioner with 5 years experience.",
				"professionalSummary": "Level 3 Early Years Educator.",
				"qualifications":      []string{"Level 3 Diploma in Early Years Education", "Paediatric First Aid"},
				"skills":              []string{"Baby room", "Toddler room"},
				"identityVerified":    true,
				"rightToWorkVerified": true,
			},
		},
		{
			// The fully set-up practitioner: every published training module
			// completed, and identity / DBS / right-to-work checks signed off.
			UID: "demo-staff-amelia", Email: "afrilexkenya+demo.staff@gmail.com",
			Role: "staff", Name: "Amelia Hughes",
			TrainingAllCourses: true, VettingComplete: true,
			Profile: map[string]any{
				"dbsStatus":              "verified",
				"phone":                  "+447700900123",
				"city":                   "Manchester",
				"age":                    int64(29),
				"yearsExperience":        int64(6),
				"qualificationLevel":     "level_3",
				"bio":                    "Level 3 qualified early years practitioner with six years across baby and toddler rooms. Calm, playful, and confident leading free-flow play.",
				"professionalSummary":    "Level 3 Early Years Educator — baby and toddler room specialist.",
				"qualifications":         []string{"Level 3 Diploma in Early Years Education", "Paediatric First Aid", "Safeguarding Level 2"},
				"skills":                 []string{"Baby room", "Toddler room", "SEN support", "Messy play", "Phonics"},
				"languages":              []string{"English", "Welsh"},
				"availabilityDays":       []string{"monday", "tuesday", "wednesday", "thursday", "friday"},
				"availabilityShifts":     []string{"morning", "afternoon", "full_day"},
				"travelDistanceMiles":    int64(12),
				"nationality":            "British",
				"rightToWorkStatus":      "British citizen",
				"rightToWorkVerified":    true,
				"identityVerified":       true,
				"dbsCertificateNumber":   "001234567890",
				"dbsIssueDate":           time.Now().AddDate(-1, 0, -20),
				"dbsExpiryDate":          time.Now().AddDate(1, 0, 0),
				"dbsWorkforce":           "childcare",
				"dbsUpdateServiceStatus": "subscribed",
				"dbsConsentGiven":        true,
				"previousRoles": []map[string]any{
					{"settingName": "Little Acorns Nursery", "roleTitle": "Room Leader — Toddlers", "duration": "2022–2025"},
					{"settingName": "Bright Beginnings Preschool", "roleTitle": "Early Years Practitioner", "duration": "2019–2022"},
				},
			},
		},
		{
			UID: "demo-admin", Email: "afrilexkenya+demo.admin@gmail.com",
			Role: "staff", Name: "Bridge Flex Admin", IsAdmin: true,
			Profile: map[string]any{
				"description": "Bridge Flex platform administrator (demo).",
				"dbsStatus":   "verified",
			},
		},
	}
}

func seedUser(ctx context.Context, authClient *firebaseauth.Client, db *firestore.Client, u demoUser, password string) error {
	// Idempotent: update the existing account rather than failing, so this can
	// be re-run after tweaking the demo content.
	if _, err := authClient.GetUser(ctx, u.UID); err != nil {
		params := (&firebaseauth.UserToCreate{}).
			UID(u.UID).Email(u.Email).Password(password).DisplayName(u.Name).EmailVerified(true)
		if _, err := authClient.CreateUser(ctx, params); err != nil {
			return fmt.Errorf("create auth user: %w", err)
		}
	} else {
		params := (&firebaseauth.UserToUpdate{}).
			Email(u.Email).Password(password).DisplayName(u.Name).EmailVerified(true)
		if _, err := authClient.UpdateUser(ctx, u.UID, params); err != nil {
			return fmt.Errorf("update auth user: %w", err)
		}
	}

	// "admin" is not a marketplace Role — it is only ever the Firebase custom
	// claim that isAdmin() checks. Without this the account 403s on every
	// admin-gated endpoint (see ../main.go for the same note).
	if u.IsAdmin {
		if err := authClient.SetCustomUserClaims(ctx, u.UID, map[string]any{"admin": true}); err != nil {
			return fmt.Errorf("set admin claim: %w", err)
		}
	}

	lat, lng := u.Lat, u.Lng
	if lat == 0 && lng == 0 {
		lat, lng = latManchester, lngManchester
	}
	profile := map[string]any{
		"role":      u.Role,
		"name":      u.Name,
		"location":  &latlng.LatLng{Latitude: lat, Longitude: lng},
		"rating":    map[string]any{"average": 0.0, "count": int64(0)},
		"createdAt": time.Now(),
		"dbsStatus": "unverified",
	}
	for k, v := range u.Profile {
		profile[k] = v
	}

	// Only profiles/ is written. In production the syncProfilePublic Eventarc
	// trigger derives profilesPublic/ from this write — unlike the emulator
	// seeder, which has to fake that because triggers don't dispatch locally.
	if _, err := db.Collection("profiles").Doc(u.UID).Set(ctx, profile); err != nil {
		return fmt.Errorf("write profiles/%s: %w", u.UID, err)
	}
	return nil
}

// seedSubscriptions puts the nursery demo accounts on a live membership, so
// the app's Membership & Subscriptions screen shows a real plan rather than
// the expired trial a fresh profile accumulates.
func seedSubscriptions(ctx context.Context, db *firestore.Client, users []demoUser) error {
	now := time.Now().UTC()
	for _, u := range users {
		if u.PlanID == "" {
			continue
		}
		if _, err := db.Collection("subscriptions").Doc(u.UID).Set(ctx, map[string]any{
			"nurseryId":          u.UID,
			"planId":             u.PlanID,
			"planName":           u.PlanName,
			"status":             "active",
			"currentPeriodStart": now,
			"currentPeriodEnd":   now.AddDate(0, 0, 30),
			"paymentMethod":      "none", // assigned by the platform, settled by invoice
			"assignedByAdmin":    true,
			"cancelAtPeriodEnd":  false,
			"updatedAt":          now,
		}, firestore.MergeAll); err != nil {
			return fmt.Errorf("write subscriptions/%s: %w", u.UID, err)
		}
		fmt.Printf("  plan   %-22s %s (active)\n", u.UID, u.PlanName)
	}
	return nil
}

// trainingModuleDoc is the slice of trainingModules/{id} this seeder needs.
type trainingModuleDoc struct {
	Published bool `firestore:"published"`
	Questions []struct {
		ID string `firestore:"id"`
	} `firestore:"questions"`
}

// seedTraining marks every published module complete for the practitioners
// flagged TrainingAllCourses — progress documents plus the denormalised
// summary the applicant view reads. Modules are read from Firestore rather
// than hard-coded, so a course added later is included automatically.
func seedTraining(ctx context.Context, db *firestore.Client, users []demoUser) error {
	docs, err := db.Collection("trainingModules").Where("published", "==", true).Documents(ctx).GetAll()
	if err != nil {
		return fmt.Errorf("read trainingModules: %w", err)
	}
	type module struct {
		id        string
		questions int64
	}
	modules := make([]module, 0, len(docs))
	for _, doc := range docs {
		var m trainingModuleDoc
		if err := doc.DataTo(&m); err != nil {
			return fmt.Errorf("read trainingModules/%s: %w", doc.Ref.ID, err)
		}
		if !m.Published {
			continue
		}
		modules = append(modules, module{id: doc.Ref.ID, questions: int64(len(m.Questions))})
	}
	if len(modules) == 0 {
		return fmt.Errorf("no published training modules — run `go run ./training -project <project>` first")
	}
	sort.Slice(modules, func(i, j int) bool { return modules[i].id < modules[j].id })

	now := time.Now().UTC()
	for _, u := range users {
		if !u.TrainingAllCourses {
			continue
		}
		profileRef := db.Collection("profiles").Doc(u.UID)
		ids := make([]string, 0, len(modules))
		for i, m := range modules {
			completedAt := now.Add(-time.Duration(len(modules)-i) * 24 * time.Hour)
			if _, err := profileRef.Collection("trainingProgress").Doc(m.id).Set(ctx, map[string]any{
				"moduleId":       m.id,
				"status":         "completed",
				"videoWatched":   true,
				"attempts":       int64(1),
				"lastScore":      m.questions,
				"bestScore":      m.questions,
				"totalQuestions": m.questions,
				"completedAt":    completedAt,
				"lastAttemptAt":  completedAt,
				"updatedAt":      completedAt,
			}); err != nil {
				return fmt.Errorf("write trainingProgress/%s/%s: %w", u.UID, m.id, err)
			}
			ids = append(ids, m.id)
		}
		if _, err := profileRef.Set(ctx, map[string]any{
			"trainingCompletedModuleIds": ids,
			"trainingUpdatedAt":          now,
			"updatedAt":                  now,
		}, firestore.MergeAll); err != nil {
			return fmt.Errorf("write profiles/%s training summary: %w", u.UID, err)
		}
		// Mirror the summary the way submitTrainingQuiz does, so a nursery's
		// applicant view is right even before syncProfilePublic runs.
		if _, err := db.Collection("profilesPublic").Doc(u.UID).Set(ctx, map[string]any{
			"trainingCompletedModuleIds": ids,
			"updatedAt":                  now,
		}, firestore.MergeAll); err != nil {
			return fmt.Errorf("write profilesPublic/%s training summary: %w", u.UID, err)
		}
		fmt.Printf("  course %-22s %d/%d modules completed\n", u.UID, len(ids), len(modules))
	}
	return nil
}

// seedVetting writes the vetting checklist, profile flags and verified
// document set that approvePractitionerVetting would produce, so a demo
// practitioner is genuinely "checks done" in the admin console and in the app.
func seedVetting(ctx context.Context, db *firestore.Client, users []demoUser) error {
	now := time.Now().UTC()
	checkedAt := now.AddDate(0, 0, -14)
	for _, u := range users {
		if !u.VettingComplete {
			continue
		}
		passed := func(note string) map[string]any {
			return map[string]any{
				"result":     "passed",
				"checkerUid": "demo-admin",
				"checkedAt":  checkedAt,
				"note":       note,
			}
		}
		if _, err := db.Collection("vetting").Doc(u.UID).Set(ctx, map[string]any{
			"uid":                 u.UID,
			"identity":            passed("Passport checked in person at interview."),
			"originalCertificate": passed("Original DBS certificate seen and copied."),
			"suitability":         passed("Suitability declaration signed; no disclosures."),
			"workforce":           passed("Child workforce DBS."),
			"barredList":          passed("Barred list check clear."),
			"updateService":       passed("Update Service status checked live."),
			"rightToWork":         passed("British passport — unrestricted right to work."),
			"qualification":       passed("Level 3 Diploma certificate verified."),
			"references":          passed("Two references taken and verified."),
			"safeguarding":        passed("Safeguarding Level 2 certificate on file."),
			"firstAid":            passed("Paediatric first aid certificate on file."),
			"updatedAt":           now,
		}); err != nil {
			return fmt.Errorf("write vetting/%s: %w", u.UID, err)
		}

		// Same profile/public fields approvePractitionerVetting sets — these
		// are the badges the app reads.
		recheckDue := now.AddDate(1, 0, 0)
		if _, err := db.Collection("profiles").Doc(u.UID).Set(ctx, map[string]any{
			"vettingStatus":       "approved",
			"dbsCheckedByKFlex":   true,
			"dbsVerifiedAt":       checkedAt,
			"dbsRecheckDue":       recheckDue,
			"dbsStatus":           "verified",
			"identityVerified":    true,
			"rightToWorkVerified": true,
			"updatedAt":           now,
		}, firestore.MergeAll); err != nil {
			return fmt.Errorf("write profiles/%s vetting: %w", u.UID, err)
		}
		if _, err := db.Collection("profilesPublic").Doc(u.UID).Set(ctx, map[string]any{
			"vettingStatus":     "approved",
			"dbsCheckedByKFlex": true,
			"dbsRecheckDue":     recheckDue,
			"dbsBadge":          "verified",
			"updatedAt":         now,
		}, firestore.MergeAll); err != nil {
			return fmt.Errorf("write profilesPublic/%s vetting: %w", u.UID, err)
		}

		documents := []struct{ docType, path string }{
			{"dbs_certificate", "dbs-documents/" + u.UID + "/dbs-certificate.pdf"},
			{"id", "personal-documents/" + u.UID + "/id/passport.pdf"},
			{"right_to_work", "personal-documents/" + u.UID + "/right_to_work/passport.pdf"},
			{"qualification", "personal-documents/" + u.UID + "/qualification/level-3-diploma.pdf"},
			{"first_aid", "personal-documents/" + u.UID + "/first_aid/paediatric-first-aid.pdf"},
			{"cv", "personal-documents/" + u.UID + "/cv/cv.pdf"},
		}
		for _, d := range documents {
			id := "demo-doc-" + u.UID + "-" + strings.ReplaceAll(d.docType, "_", "-")
			if _, err := db.Collection("documents").Doc(id).Set(ctx, map[string]any{
				"uid":         u.UID,
				"type":        d.docType,
				"storagePath": d.path,
				"status":      "verified",
				"uploadedAt":  now.AddDate(0, 0, -20),
				"reviewedAt":  checkedAt,
			}); err != nil {
				return fmt.Errorf("write documents/%s: %w", id, err)
			}
		}
		fmt.Printf("  checks %-22s 11/11 vetting checks, %d documents verified\n", u.UID, len(documents))
	}
	return nil
}

func seedShifts(ctx context.Context, db *firestore.Client) error {
	now := time.Now()
	nursery := "demo-nursery-sunnydale"
	staff := "demo-staff-amelia"

	// Enough shifts, at varied rates/rooms/dates, to fill the browse feed on a
	// tall phone screen — App Store screenshots of a two-item list look like an
	// empty product. StartHour varies too, so the list isn't visibly templated.
	shifts := []struct {
		ID        string
		Title     string
		Status    string
		Booked    []string
		PayRate   float64
		DayOff    int // days from now
		StartHour int
		Hours     int
		Capacity  int64
		Room      string
		AgeGroup  string
		Children  int64
		Duties    []string
		Reqs      []string
	}{
		{
			ID: "demo-shift-open-baby", Title: "Morning cover — Baby room", Status: "open",
			PayRate: 14.50, DayOff: 2, StartHour: 8, Hours: 5, Capacity: 1,
			Room: "Baby room", AgeGroup: "3 months – 2 years", Children: 8,
			Duties: []string{"Support free-flow play", "Nappy changes and feeds", "Record daily observations"},
			Reqs:   []string{"Level 2 or above", "Valid DBS", "Paediatric first aid desirable"},
		},
		{
			ID: "demo-shift-open-toddler", Title: "Full day — Toddler room", Status: "open",
			PayRate: 15.00, DayOff: 4, StartHour: 8, Hours: 9, Capacity: 2,
			Room: "Toddler room", AgeGroup: "2 – 3 years", Children: 12,
			Duties: []string{"Lead messy play session", "Support lunch and nap routine", "Garden supervision"},
			Reqs:   []string{"Level 3 preferred", "Valid DBS"},
		},
		{
			ID: "demo-shift-open-preschool", Title: "Afternoon cover — Pre-school room", Status: "open",
			PayRate: 13.75, DayOff: 6, StartHour: 12, Hours: 6, Capacity: 1,
			Room: "Pre-school room", AgeGroup: "3 – 5 years", Children: 16,
			Duties: []string{"Phonics activity", "Outdoor learning", "Tidy-up and handover"},
			Reqs:   []string{"Level 2 or above", "Valid DBS"},
		},
		{
			ID: "demo-shift-open-lunch", Title: "Lunch cover — Toddler room", Status: "open",
			PayRate: 13.00, DayOff: 3, StartHour: 11, Hours: 4, Capacity: 1,
			Room: "Toddler room", AgeGroup: "2 – 3 years", Children: 10,
			Duties: []string{"Serve and support lunch", "Nappy changes", "Settle children for nap"},
			Reqs:   []string{"Level 2 or above", "Valid DBS"},
		},
		{
			ID: "demo-shift-open-sen", Title: "1:1 SEN support — Pre-school", Status: "open",
			PayRate: 17.50, DayOff: 5, StartHour: 9, Hours: 7, Capacity: 1,
			Room: "Pre-school room", AgeGroup: "3 – 5 years", Children: 1,
			Duties: []string{"Dedicated 1:1 support", "Follow the child's care plan", "Liaise with the room leader"},
			Reqs:   []string{"Level 3", "Valid DBS", "SEN experience essential"},
		},
		{
			ID: "demo-shift-open-late", Title: "Late shift — Baby room", Status: "open",
			PayRate: 16.00, DayOff: 8, StartHour: 13, Hours: 5, Capacity: 1,
			Room: "Baby room", AgeGroup: "3 months – 2 years", Children: 6,
			Duties: []string{"Afternoon bottles and teas", "Prepare handover notes", "Closing tidy-down"},
			Reqs:   []string{"Level 3 preferred", "Valid DBS"},
		},
		{
			ID: "demo-shift-booked", Title: "Early shift — Baby room", Status: "booked",
			Booked: []string{staff}, PayRate: 15.50, DayOff: 1, StartHour: 7, Hours: 8, Capacity: 1,
			Room: "Baby room", AgeGroup: "3 months – 2 years", Children: 6,
			Duties: []string{"Opening setup", "Breakfast service", "Key-person observations"},
			Reqs:   []string{"Level 3", "Valid DBS"},
		},
	}

	// Shift hours are wall-clock times at a Manchester nursery, so build them in
	// UK time rather than whatever zone this command happens to run in —
	// seeding from Nairobi otherwise stored an "08:00" shift as 05:00 UTC, and
	// it rendered as a 5am start for anyone viewing it.
	uk, err := time.LoadLocation("Europe/London")
	if err != nil {
		uk = time.UTC
		fmt.Println("  warn: Europe/London tzdata unavailable, falling back to UTC")
	}

	for _, s := range shifts {
		day := now.In(uk).AddDate(0, 0, s.DayOff)
		start := time.Date(day.Year(), day.Month(), day.Day(), s.StartHour, 0, 0, 0, uk)
		doc := map[string]any{
			"nurseryId": nursery,
			"title":     s.Title,
			"description": fmt.Sprintf(
				"%s cover in our %s. Friendly, well-resourced setting a short walk from Oxford Road.",
				s.AgeGroup, strings.ToLower(s.Room),
			),
			"date":             start.Format("2006-01-02"),
			"startTime":        start,
			"endTime":          start.Add(time.Duration(s.Hours) * time.Hour),
			"payRate":          s.PayRate,
			"status":           s.Status,
			"capacity":         s.Capacity,
			"paymentStatus":    "not_required",
			"createdAt":        now.Add(-time.Duration(s.DayOff) * time.Hour),
			"room":             s.Room,
			"ageGroup":         s.AgeGroup,
			"numberOfChildren": s.Children,
			"expectedDuties":   s.Duties,
			"requirements":     s.Reqs,
			"bookedStaffId":    nil,
		}
		if len(s.Booked) > 0 {
			doc["bookedStaffId"] = s.Booked[0]
			doc["bookedStaffIds"] = s.Booked
			doc["firstAcceptedAt"] = now.Add(-2 * time.Hour)
		}
		if _, err := db.Collection("shifts").Doc(s.ID).Set(ctx, doc); err != nil {
			return fmt.Errorf("write shifts/%s: %w", s.ID, err)
		}
		fmt.Printf("  shift  %-26s %-34s £%.2f  %s\n", s.ID, s.Title, s.PayRate, s.Status)
	}
	return nil
}

// seedCommunication writes the chat session and notification that the
// onShiftBooked trigger would have produced for demo-shift-booked, since that
// shift was written directly rather than accepted through acceptShift.
func seedCommunication(ctx context.Context, db *firestore.Client) error {
	now := time.Now()
	nursery := "demo-nursery-sunnydale"
	staff := "demo-staff-amelia"

	if _, err := db.Collection("chatSessions").Doc("demo-session").Set(ctx, map[string]any{
		"shiftId":        "demo-shift-booked",
		"participantIds": []string{nursery, staff},
		"createdAt":      now.Add(-2 * time.Hour),
		"lastMessageAt":  now.Add(-90 * time.Minute),
	}); err != nil {
		return fmt.Errorf("write chatSessions/demo-session: %w", err)
	}

	msgs := []struct {
		ID, Sender, Text string
		AgoMinutes       int
	}{
		{"demo-msg-1", nursery, "Hi Amelia — thanks for picking up tomorrow's early shift! Doors open at 7:15.", 115},
		{"demo-msg-2", staff, "Perfect, I'll be there for 7:15. Anything I should bring?", 100},
		{"demo-msg-3", nursery, "Just your DBS card for the file. See you tomorrow!", 90},
	}
	for _, m := range msgs {
		if _, err := db.Collection("chatSessions").Doc("demo-session").
			Collection("messages").Doc(m.ID).Set(ctx, map[string]any{
			"senderId":  m.Sender,
			"text":      m.Text,
			"createdAt": now.Add(-time.Duration(m.AgoMinutes) * time.Minute),
		}); err != nil {
			return fmt.Errorf("write message %s: %w", m.ID, err)
		}
	}

	notifs := []struct {
		ID, UID, Type string
		Payload       map[string]any
		Read          bool
	}{
		{"demo-notif-booked", staff, "shift_booked", map[string]any{"shiftId": "demo-shift-booked"}, false},
		{"demo-notif-match", staff, "new_matching_shift", map[string]any{"shiftId": "demo-shift-open-toddler"}, false},
		{"demo-notif-rating", staff, "rating_received", map[string]any{"shiftId": "demo-shift-booked"}, true},
	}
	for _, n := range notifs {
		if _, err := db.Collection("notifications").Doc(n.ID).Set(ctx, map[string]any{
			"uid":       n.UID,
			"type":      n.Type,
			"payload":   n.Payload,
			"read":      n.Read,
			"createdAt": now.Add(-30 * time.Minute),
		}); err != nil {
			return fmt.Errorf("write notifications/%s: %w", n.ID, err)
		}
	}
	fmt.Println("  chat   demo-session           3 messages")
	fmt.Println("  notifs demo-notif-*           3 notifications")
	return nil
}

// seedRating gives the staff demo account a visible rating, so profile and
// review screens aren't empty. Written directly rather than via createRating
// because the aggregate is recomputed by a trigger we mirror here.
func seedRating(ctx context.Context, db *firestore.Client) error {
	now := time.Now()
	if _, err := db.Collection("ratings").Doc("demo-rating-1").Set(ctx, map[string]any{
		"shiftId":   "demo-shift-booked",
		"raterId":   "demo-nursery-sunnydale",
		"rateeId":   "demo-staff-amelia",
		"score":     int64(5),
		"comment":   "Amelia settled straight into the baby room and was brilliant with the children. Would book again.",
		"createdAt": now.Add(-24 * time.Hour),
		"categoryScores": map[string]any{
			"communication":   int64(5),
			"punctuality":     int64(5),
			"professionalism": int64(5),
			"reliability":     int64(5),
			"childEngagement": int64(5),
		},
	}); err != nil {
		return fmt.Errorf("write ratings/demo-rating-1: %w", err)
	}

	// Deliberately does NOT write profiles/{uid}.rating. In production the
	// onRatingReceived trigger *increments* the aggregate off this write, so
	// seeding the aggregate by hand as well double-counts it (a manual
	// count:1 plus the trigger's +1 showed up as count:2).
	fmt.Println("  rating demo-rating-1          5★ for demo-staff-amelia")
	return nil
}

// seedInvoices gives the demo nursery a billing history so the Invoices tab,
// an invoice's detail page and the billing summary are populated on a first
// run — the live project has no real invoices, so without this every billing
// screen is an empty state. The stored totals are derived from the same line
// items the app renders, so the two can't disagree.
func seedInvoices(ctx context.Context, db *firestore.Client) error {
	now := time.Now()
	const (
		nurseryID   = "demo-nursery-sunnydale"
		nurseryName = "Sunnydale Day Nursery"
	)

	type line struct {
		description string
		quantity    float64
		unitPence   int64
		shiftID     string
	}
	type invoice struct {
		id, number string
		issuedAt   time.Time
		dueAt      time.Time
		status     string
		paidAt     *time.Time
		lines      []line
	}

	paidAt := now.AddDate(0, 0, -18)
	invoices := []invoice{
		{
			id: "demo-invoice-paid", number: "INV-2026-0101",
			issuedAt: now.AddDate(0, 0, -21), dueAt: now.AddDate(0, 0, -14),
			status: "paid", paidAt: &paidAt,
			lines: []line{
				{"Early shift — Baby room (Amelia R.)", 8, 1550, "demo-shift-booked"},
				{"Morning cover — Baby room (Amelia R.)", 6, 1450, "demo-shift-open-baby"},
			},
		},
		{
			id: "demo-invoice-issued", number: "INV-2026-0114",
			issuedAt: now.AddDate(0, 0, -4), dueAt: now.AddDate(0, 0, 3),
			status: "issued",
			lines: []line{
				{"Full day — Toddler room (Amelia R.)", 9, 1500, "demo-shift-open-toddler"},
				{"Lunch cover — Toddler room (Amelia R.)", 3, 1300, "demo-shift-open-lunch"},
			},
		},
		{
			id: "demo-invoice-overdue", number: "INV-2026-0108",
			issuedAt: now.AddDate(0, 0, -12), dueAt: now.AddDate(0, 0, -5),
			status: "overdue",
			lines: []line{
				{"1:1 SEN support — Pre-school (Amelia R.)", 7, 1750, "demo-shift-open-sen"},
			},
		},
	}

	for _, inv := range invoices {
		var subtotal int64
		items := make([]map[string]any, 0, len(inv.lines))
		for _, l := range inv.lines {
			total := int64(math.Round(l.quantity * float64(l.unitPence)))
			subtotal += total
			items = append(items, map[string]any{
				"type":        "staffing",
				"description": l.description,
				"quantity":    l.quantity,
				"unitPence":   l.unitPence,
				"totalPence":  total,
				"shiftId":     l.shiftID,
			})
		}
		vat := int64(math.Round(float64(subtotal) * 0.2))

		doc := map[string]any{
			"invoiceNumber":    inv.number,
			"nurseryId":        nurseryID,
			"nurseryName":      nurseryName,
			"billingAddress":   "12 Daleside Road, Manchester M14 5TP",
			"billingEmail":     "afrilexkenya+demo.nursery@gmail.com",
			"companyNumber":    "09876543",
			"issueDate":        inv.issuedAt,
			"dueDate":          inv.dueAt,
			"status":           inv.status,
			"type":             "weekly_staffing",
			"lineItems":        items,
			"subtotalPence":    subtotal,
			"vatRate":          0.2,
			"vatPence":         vat,
			"totalPence":       subtotal + vat,
			"paymentMethod":    "card",
			"paymentReference": "",
			"notes":            "Thank you for booking with KFlex.",
			"stripeHostedUrl":  "",
		}
		if inv.paidAt != nil {
			doc["paidAt"] = *inv.paidAt
			doc["paymentReference"] = "pi_demo_" + inv.id
		}
		if _, err := db.Collection("invoices").Doc(inv.id).Set(ctx, doc); err != nil {
			return fmt.Errorf("write invoices/%s: %w", inv.id, err)
		}
		fmt.Printf("  invoice %-20s %-14s £%.2f  %s\n",
			inv.id, inv.number, float64(subtotal+vat)/100, inv.status)
	}
	return nil
}

func deleteAll(ctx context.Context, authClient *firebaseauth.Client, db *firestore.Client, users []demoUser) error {
	// Chat messages are a subcollection, so they need removing before the
	// parent session document.
	msgs := db.Collection("chatSessions").Doc("demo-session").Collection("messages").Documents(ctx)
	for {
		d, err := msgs.Next()
		if err == iterator.Done {
			break
		}
		if err != nil {
			return fmt.Errorf("iterate messages: %w", err)
		}
		if _, err := d.Ref.Delete(ctx); err != nil {
			return fmt.Errorf("delete message: %w", err)
		}
	}

	docs := []struct{ Collection, ID string }{
		{"chatSessions", "demo-session"},
		{"shifts", "demo-shift-open-baby"},
		{"shifts", "demo-shift-open-toddler"},
		{"shifts", "demo-shift-open-preschool"},
		{"shifts", "demo-shift-open-lunch"},
		{"shifts", "demo-shift-open-sen"},
		{"shifts", "demo-shift-open-late"},
		{"shifts", "demo-shift-booked"},
		{"notifications", "demo-notif-booked"},
		{"notifications", "demo-notif-match"},
		{"notifications", "demo-notif-rating"},
		{"invoices", "demo-invoice-paid"},
		{"invoices", "demo-invoice-issued"},
		{"invoices", "demo-invoice-overdue"},
		{"ratings", "demo-rating-1"},
	}
	for _, d := range docs {
		if _, err := db.Collection(d.Collection).Doc(d.ID).Delete(ctx); err != nil {
			return fmt.Errorf("delete %s/%s: %w", d.Collection, d.ID, err)
		}
		fmt.Printf("  deleted %s/%s\n", d.Collection, d.ID)
	}

	for _, u := range users {
		// Subcollections and the per-user records the seed wrote alongside
		// the profile have to go first: deleting the parent document leaves
		// them orphaned.
		progress := db.Collection("profiles").Doc(u.UID).Collection("trainingProgress").Documents(ctx)
		for {
			d, err := progress.Next()
			if err == iterator.Done {
				break
			}
			if err != nil {
				return fmt.Errorf("iterate trainingProgress for %s: %w", u.UID, err)
			}
			if _, err := d.Ref.Delete(ctx); err != nil {
				return fmt.Errorf("delete trainingProgress/%s: %w", u.UID, err)
			}
		}

		documents, err := db.Collection("documents").Where("uid", "==", u.UID).Documents(ctx).GetAll()
		if err != nil {
			return fmt.Errorf("list documents for %s: %w", u.UID, err)
		}
		for _, d := range documents {
			if _, err := d.Ref.Delete(ctx); err != nil {
				return fmt.Errorf("delete document %s: %w", d.Ref.ID, err)
			}
		}

		for _, item := range []struct{ Collection, ID string }{
			{"vetting", u.UID},
			{"subscriptions", u.UID},
			{"profiles", u.UID},
			{"profilesPublic", u.UID},
		} {
			if _, err := db.Collection(item.Collection).Doc(item.ID).Delete(ctx); err != nil {
				return fmt.Errorf("delete %s/%s: %w", item.Collection, item.ID, err)
			}
		}
		if err := authClient.DeleteUser(ctx, u.UID); err != nil {
			fmt.Printf("  warn: delete auth user %s: %v\n", u.UID, err)
		}
		fmt.Printf("  deleted user %s\n", u.UID)
	}
	return nil
}
