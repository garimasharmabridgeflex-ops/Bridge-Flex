package function

import (
	"strings"
	"testing"
)

// The console composer advertises these placeholders, so a message typed into
// it must arrive with every one of them filled in. A literal "{{first_name}}"
// in an inbox is the exact bug this covers.
func TestComposeAdminMessageResolvesEveryPlaceholder(t *testing.T) {
	body := "Hello {{first_name}} ({{name}}), this is a test. Visit {{appUrl}} and {{ctaLabel}} at {{ctaUrl}}."
	got := composeAdminMessage(body, "Amelia Okoye", "Upload your DBS", "https://kvision-503115.web.app/documents")

	if strings.Contains(got["body"], "{{") || strings.Contains(got["body"], "}}") {
		t.Fatalf("unresolved placeholder left in body: %q", got["body"])
	}
	if !strings.Contains(got["body"], "Hello Amelia (Amelia Okoye)") {
		t.Errorf("name placeholders not resolved as first name + full name: %q", got["body"])
	}
	if !strings.Contains(got["body"], "Upload your DBS at https://kvision-503115.web.app/documents") {
		t.Errorf("CTA tokens not resolved: %q", got["body"])
	}
	if got["ctaLabel"] != "Upload your DBS" {
		t.Errorf("ctaLabel = %q, want the button text", got["ctaLabel"])
	}
	if got["ctaUrl"] != "https://kvision-503115.web.app/documents" {
		t.Errorf("ctaUrl = %q, want the supplied link", got["ctaUrl"])
	}
}

func TestComposeAdminMessageFallsBackOnName(t *testing.T) {
	got := composeAdminMessage("Hi {{first_name}},", "", "", "")
	if !strings.HasPrefix(got["body"], "Hi there,") {
		t.Errorf("blank name should greet neutrally, got %q", got["body"])
	}
	if _, ok := got["ctaLabel"]; ok {
		t.Error("no call-to-action was set, so the mailer must not be given a button")
	}
}

func TestComposeAdminMessageCompletesHalfSetCallToAction(t *testing.T) {
	// Label but no link: the button still needs a destination.
	if got := composeAdminMessage("Body", "Sam Taylor", "Open the app", ""); got["ctaUrl"] != appHomeURL {
		t.Errorf("ctaUrl = %q, want %q", got["ctaUrl"], appHomeURL)
	}
	// Link but no label: the button still needs text.
	if got := composeAdminMessage("Body", "Sam Taylor", "", "https://example.com/x"); got["ctaLabel"] != "Open K Flex" {
		t.Errorf("ctaLabel = %q, want a default label", got["ctaLabel"])
	}
}

// Notifications go through personalise() instead of the composer, and they fan
// one body out to a whole audience, so the per-recipient greeting has to land
// there too — otherwise "Hi {{first_name}}" reaches every phone with the braces
// still in it.
func TestPersonaliseFillsGreetingAndAppLink(t *testing.T) {
	got := personalise("Hi {{first_name}} ({{name}}), download at {{appUrl}}", "Amelia Okoye")
	const want = "Hi Amelia (Amelia Okoye), download at " + appHomeURL
	if got != want {
		t.Errorf("personalise = %q, want %q", got, want)
	}
}

func TestPersonaliseGreetsNeutrallyWithoutAName(t *testing.T) {
	if got := personalise("Hi {{first_name}},", ""); got != "Hi there," {
		t.Errorf("personalise = %q, want a neutral greeting", got)
	}
}

func TestComposeAdminMessageKeepsPlainMessageIntact(t *testing.T) {
	got := composeAdminMessage("Line one.\n\nLine two.", "Priya Shah", "", "")
	if got["body"] != "Line one.\n\nLine two." {
		t.Errorf("body = %q, want it unchanged", got["body"])
	}
}
