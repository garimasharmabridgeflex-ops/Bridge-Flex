
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:geolocator/geolocator.dart';
import 'package:go_router/go_router.dart';
import 'package:image_picker/image_picker.dart';

import '../../../app/providers.dart';
import '../../../app/theme.dart';
import '../../../core/api/api_exception.dart';
import '../../../shared/constants/countries.dart';
import '../../../shared/constants/profile_options.dart';
import '../../../shared/constants/uk_locations.dart';
import '../../../shared/widgets/app_text_field.dart';
import '../../../shared/widgets/chip_multi_select.dart';
import '../../../shared/widgets/chip_or_other_select.dart';
import '../../../shared/widgets/labeled_autocomplete_field.dart';
import '../../../shared/widgets/number_stepper.dart';
import '../../../shared/widgets/phone_field.dart';
import '../../../shared/widgets/photo_source_sheet.dart';
import '../../../shared/widgets/primary_button.dart';
import '../../../shared/widgets/uk_postcode_field.dart';
import '../../../shared/services/uk_geocoding.dart';
import '../domain/profile.dart';

class EditProfileScreen extends ConsumerStatefulWidget {
  const EditProfileScreen({super.key});

  @override
  ConsumerState<EditProfileScreen> createState() => _EditProfileScreenState();
}

class _EditProfileScreenState extends ConsumerState<EditProfileScreen> {
  final _name = TextEditingController();
  final _phone = TextEditingController();
  final _description = TextEditingController();
  final _address = TextEditingController();
  final _openingHours = TextEditingController();
  final _bio = TextEditingController();

  // Nursery detail controllers.
  final _registeredCompanyName = TextEditingController();
  final _ofstedRegNumber = TextEditingController();
  final _website = TextEditingController();
  final _postcode = TextEditingController();
  final _email = TextEditingController();
  final _shortDescription = TextEditingController();

  // Staff detail controllers.
  final _city = TextEditingController();
  final _professionalSummary = TextEditingController();
  final _dbsCertificateNumber = TextEditingController();
  final _nationality = TextEditingController();
  final _ageController = TextEditingController();

  String _fullPhone = '+44 ';
  bool _phoneValid = true;
  bool _loading = false;
  bool _initialized = false;
  int _yearsExperience = 0;
  QualificationLevel _qualification = QualificationLevel.none;
  OfstedRating _ofsted = OfstedRating.notRated;
  String? _photoUrl;
  Uint8List? _newPhotoBytes;
  List<String> _photos = [];
  bool _recoveredChecked = false;
  int _recoveredRetries = 0;

  NurseryType _nurseryType = NurseryType.unspecified;
  List<String> _facilities = [];
  int? _yearEstablishedValue;

  int _travelDistanceMiles = 10;
  List<String> _languages = [];
  List<String> _qualifications = [];
  List<String> _skills = [];
  List<String> _availabilityDays = [];
  List<String> _availabilityShifts = [];
  DateTime? _dbsExpiryDate;
  String _visaStatus = '';
  String _rightToWorkStatus = '';
  double? _lat;
  double? _lng;

  void _hydrate(Profile profile) {
    if (_initialized) return;
    _name.text = profile.name;
    final (dialCode, local) = splitPhone(profile.phone);
    _phone.text = local;
    _fullPhone = profile.phone.isNotEmpty ? profile.phone : '$dialCode ';
    _description.text = profile.description;
    _address.text = profile.address;
    _openingHours.text = profile.openingHours;
    _bio.text = profile.bio;
    _yearsExperience = profile.yearsExperience;
    _qualification = profile.qualificationLevel;
    _ofsted = profile.ofstedRating;
    _photoUrl = profile.photoUrl.isNotEmpty ? profile.photoUrl : null;
    _photos = List<String>.from(profile.photos);

    _registeredCompanyName.text = profile.registeredCompanyName;
    _ofstedRegNumber.text = profile.ofstedRegNumber;
    _yearEstablishedValue = profile.yearEstablished > 0 ? profile.yearEstablished : null;
    _website.text = profile.website;
    _postcode.text = profile.postcode;
    _email.text = profile.email;
    _shortDescription.text = profile.shortDescription;
    _nurseryType = profile.nurseryType;
    _facilities = List<String>.from(profile.facilities);

    _ageController.text = (profile.age != null && profile.age! > 0) ? '${profile.age}' : '';
    _city.text = profile.city;
    _professionalSummary.text = profile.professionalSummary;
    _dbsCertificateNumber.text = profile.dbsCertificateNumber;
    _nationality.text = profile.nationality;
    _visaStatus = profile.visaStatus;
    _rightToWorkStatus = profile.rightToWorkStatus;
    _travelDistanceMiles = profile.travelDistanceMiles > 0 ? profile.travelDistanceMiles : 10;
    _languages = List<String>.from(profile.languages);
    _qualifications = List<String>.from(profile.qualifications);
    _skills = List<String>.from(profile.skills);
    _availabilityDays = List<String>.from(profile.availabilityDays);
    _availabilityShifts = List<String>.from(profile.availabilityShifts);
    _dbsExpiryDate = profile.dbsExpiryDate;
    _lat = profile.lat;
    _lng = profile.lng;

    _initialized = true;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_recoveredChecked) return;
    _recoveredChecked = true;
    // Applying a recovered photo uploads it, which calls setState — defer to
    // after this frame rather than mutating state during build.
    WidgetsBinding.instance.addPostFrameCallback((_) => _applyRecoveredPick());
  }

  @override
  void dispose() {
    _name.dispose();
    _phone.dispose();
    _description.dispose();
    _address.dispose();
    _openingHours.dispose();
    _bio.dispose();
    _registeredCompanyName.dispose();
    _ofstedRegNumber.dispose();
    _website.dispose();
    _postcode.dispose();
    _email.dispose();
    _shortDescription.dispose();
    _city.dispose();
    _professionalSummary.dispose();
    _dbsCertificateNumber.dispose();
    _nationality.dispose();
    _ageController.dispose();
    super.dispose();
  }

  Future<void> _pickYearEstablished() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: DateTime(_yearEstablishedValue ?? now.year),
      firstDate: DateTime(1900),
      lastDate: now,
      initialDatePickerMode: DatePickerMode.year,
    );
    if (picked != null) setState(() => _yearEstablishedValue = picked.year);
  }

  Future<void> _pickPhoto() async {
    final picked = await pickImageWithSourceSheet(context);
    if (picked == null) return;
    final bytes = await picked.readAsBytes();
    setState(() => _newPhotoBytes = bytes);
  }

  static const _maxNurseryPhotos = 5;

  Future<void> _addNurseryPhoto() async {
    if (_photos.length >= _maxNurseryPhotos) return;
    final picked = await pickImageWithSourceSheet(context);
    if (picked == null) return;
    await _uploadNurseryPhoto(picked);
  }

  /// Uses a photo the OS handed back after Android destroyed the app to make
  /// room for the camera.
  ///
  /// Taking a photo launches a separate camera activity; under memory pressure
  /// Android kills the Flutter activity, the app cold-starts on the shifts tab
  /// and the picker's result is lost. [captureLostPick] (main.dart) stashes it
  /// in [recoveredPickProvider], and without this the nursery's photo was
  /// silently dropped. This is the same recovery the DBS screen performs.
  Future<void> _applyRecoveredPick() async {
    if (!mounted) return;
    final recovered = ref.read(recoveredPickProvider);
    if (recovered == null) return;

    final user = ref.read(authStateProvider).valueOrNull;
    if (user == null) {
      // Cold start: Auth has not resolved yet. Retry briefly rather than
      // dropping the photo, but do not spin forever for a signed-out user.
      if (_recoveredRetries++ < 10) {
        await Future<void>.delayed(const Duration(seconds: 1));
        if (mounted) await _applyRecoveredPick();
      }
      return;
    }

    Profile? profile;
    try {
      profile = await ref.read(ownProfileProvider.future);
    } catch (_) {
      return;
    }
    if (!mounted) return;

    ref.read(recoveredPickProvider.notifier).state = null;

    if (profile?.role != UserRole.nursery) {
      final bytes = await recovered.readAsBytes();
      if (!mounted) return;
      setState(() => _newPhotoBytes = bytes);
      return;
    }

    // Hydrate the saved list first: updateProfile(photos: ...) replaces the
    // whole array, so uploading from an empty list would drop the photos the
    // nursery had already added.
    _photos = List<String>.from(profile?.photos ?? const <String>[]);
    await _uploadNurseryPhoto(recovered);
  }

  Future<void> _uploadNurseryPhoto(XFile picked) async {
    if (_photos.length >= _maxNurseryPhotos) return;
    final user = ref.read(authStateProvider).valueOrNull;
    if (user == null) return;
    try {
      setState(() => _loading = true);
      final bytes = await picked.readAsBytes();
      final url = await ref.read(profileRepositoryProvider).uploadNurseryPhotoBytes(
            uid: user.uid,
            bytes: bytes,
            index: _photos.length + 1,
          );
      setState(() => _photos.add(url));
      await ref.read(profileRepositoryProvider).updateProfile(photos: _photos);
      ref.invalidate(ownProfileProvider);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Nursery photo added!')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Failed to add photo: $e'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _pickDbsExpiryDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _dbsExpiryDate ?? DateTime.now().add(const Duration(days: 365)),
      firstDate: DateTime.now(),
      lastDate: DateTime.now().add(const Duration(days: 365 * 10)),
    );
    if (picked != null) setState(() => _dbsExpiryDate = picked);
  }

  Future<void> _detectLocation() async {
    setState(() => _loading = true);
    try {
      bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Location services are disabled on device.')),
          );
        }
        return;
      }
      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
        if (permission == LocationPermission.denied) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Location permission denied.')),
            );
          }
          return;
        }
      }
      if (permission == LocationPermission.deniedForever) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Location permission permanently denied.')),
          );
        }
        return;
      }
      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(accuracy: LocationAccuracy.medium),
      );
      await ref.read(profileRepositoryProvider).updateProfile(
            lat: pos.latitude,
            lng: pos.longitude,
          );
      ref.invalidate(ownProfileProvider);
      final user = ref.read(authStateProvider).valueOrNull;
      if (user != null) {
        ref.invalidate(publicProfileProvider(user.uid));
      }
      setState(() {
        _lat = pos.latitude;
        _lng = pos.longitude;
      });
      final placeName = await reverseGeocodeUK(pos.latitude, pos.longitude);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(placeName != null ? 'Location set: $placeName' : 'Location set.'),
        ));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Location error: $e')));
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _save(UserRole role) async {
    final user = ref.read(authStateProvider).valueOrNull;
    setState(() => _loading = true);
    try {
      String? uploadedPhotoUrl;
      if (_newPhotoBytes != null && user != null) {
        uploadedPhotoUrl = await ref
            .read(profileRepositoryProvider)
            .uploadProfilePhotoBytes(uid: user.uid, bytes: _newPhotoBytes!);
      }
      await ref.read(profileRepositoryProvider).updateProfile(
            name: _name.text.trim(),
            phone: _fullPhone.trim(),
            photoUrl: uploadedPhotoUrl ?? _photoUrl,
            description: role == UserRole.nursery ? _description.text.trim() : null,
            photos: role == UserRole.nursery ? _photos : null,
            address: role == UserRole.nursery ? _address.text.trim() : null,
            openingHours: role == UserRole.nursery ? _openingHours.text.trim() : null,
            ofstedRating: role == UserRole.nursery ? _ofsted : null,
            bio: role == UserRole.staff ? _bio.text.trim() : null,
            yearsExperience: role == UserRole.staff ? _yearsExperience : null,
            qualificationLevel: role == UserRole.staff ? _qualification : null,
            registeredCompanyName: role == UserRole.nursery ? _registeredCompanyName.text.trim() : null,
            ofstedRegNumber: role == UserRole.nursery ? _ofstedRegNumber.text.trim() : null,
            yearEstablished: role == UserRole.nursery ? (_yearEstablishedValue ?? 0) : null,
            website: role == UserRole.nursery ? _website.text.trim() : null,
            postcode: role == UserRole.nursery ? _postcode.text.trim() : null,
            email: role == UserRole.nursery ? _email.text.trim() : null,
            shortDescription: role == UserRole.nursery ? _shortDescription.text.trim() : null,
            nurseryType: role == UserRole.nursery ? _nurseryType : null,
            facilities: role == UserRole.nursery ? _facilities : null,
            age: role == UserRole.staff ? int.tryParse(_ageController.text.trim()) : null,
            city: role == UserRole.staff ? _city.text.trim() : null,
            travelDistanceMiles: role == UserRole.staff ? _travelDistanceMiles : null,
            languages: role == UserRole.staff ? _languages : null,
            professionalSummary: role == UserRole.staff ? _professionalSummary.text.trim() : null,
            qualifications: role == UserRole.staff ? _qualifications : null,
            skills: role == UserRole.staff ? _skills : null,
            availabilityDays: role == UserRole.staff ? _availabilityDays : null,
            availabilityShifts: role == UserRole.staff ? _availabilityShifts : null,
            dbsCertificateNumber: role == UserRole.staff ? _dbsCertificateNumber.text.trim() : null,
            dbsExpiryDate: role == UserRole.staff ? _dbsExpiryDate : null,
            nationality: role == UserRole.staff ? _nationality.text.trim() : null,
            visaStatus: role == UserRole.staff ? _visaStatus : null,
            rightToWorkStatus: role == UserRole.staff ? _rightToWorkStatus : null,
          );
      _initialized = false;
      ref.invalidate(ownProfileProvider);
      if (user != null) {
        ref.invalidate(publicProfileProvider(user.uid));
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Profile updated successfully!')),
        );
        context.pop();
      }
    } on ApiException catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Failed to update profile: $e')));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Widget _sectionHeader(BuildContext context, String label) => Padding(
        padding: const EdgeInsets.only(top: AppSpacing.lg, bottom: 8),
        child: Text(label, style: Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w800)),
      );

  @override
  Widget build(BuildContext context) {
    final profileAsync = ref.watch(ownProfileProvider);
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(title: const Text('Edit profile')),
      body: profileAsync.when(skipLoadingOnRefresh: true,
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(child: Text('$e')),
        data: (profile) {
          if (profile == null) return const SizedBox.shrink();
          _hydrate(profile);
          final isNursery = profile.role == UserRole.nursery;
          return SingleChildScrollView(
            padding: const EdgeInsets.all(AppSpacing.lg),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: GestureDetector(
                    onTap: _pickPhoto,
                    child: Stack(
                      children: [
                        CircleAvatar(
                          radius: 44,
                          backgroundColor: scheme.primary.withValues(alpha: 0.12),
                          backgroundImage: _newPhotoBytes != null
                              ? MemoryImage(_newPhotoBytes!)
                              : (_photoUrl != null ? NetworkImage(_photoUrl!) : null) as ImageProvider?,
                          child: (_newPhotoBytes == null && _photoUrl == null)
                              ? Icon(Icons.person_outline_rounded, size: 40, color: scheme.primary)
                              : null,
                        ),
                        Positioned(
                          bottom: 0,
                          right: 0,
                          child: Container(
                            padding: const EdgeInsets.all(6),
                            decoration: BoxDecoration(color: scheme.primary, shape: BoxShape.circle),
                            child: const Icon(Icons.edit_rounded, size: 14, color: Colors.white),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: AppSpacing.xl),
                AppTextField(label: 'Name', controller: _name, prefixIcon: Icons.person_outline_rounded),
                const SizedBox(height: AppSpacing.md),
                PhoneField(
                  controller: _phone,
                  initialDialCode: '+44',
                  onChanged: (full) => setState(() => _fullPhone = full),
                  onValidityChanged: (valid) {
                    if (_phoneValid != valid && mounted) {
                      setState(() => _phoneValid = valid);
                    }
                  },
                ),
                const SizedBox(height: AppSpacing.md),
                OutlinedButton.icon(
                  onPressed: _loading ? null : _detectLocation,
                  icon: const Icon(Icons.my_location_rounded),
                  label: const Text('Detect & update location (GPS)'),
                ),
                if (_lat != null && _lng != null) ...[
                  const SizedBox(height: 8),
                  _LocationStatus(lat: _lat!, lng: _lng!),
                ],
                const SizedBox(height: AppSpacing.md),
                if (isNursery) ...[
                  AppTextField(
                    label: 'Address',
                    controller: _address,
                    prefixIcon: Icons.place_outlined,
                  ),
                  const SizedBox(height: AppSpacing.md),
                  UkPostcodeField(
                    controller: _postcode,
                    onResolved: (details) {
                      if (_address.text.trim().isEmpty && details.district.isNotEmpty) {
                        _address.text = details.district;
                      }
                    },
                  ),
                  const SizedBox(height: AppSpacing.md),
                  AppTextField(
                    label: 'About nursery',
                    controller: _description,
                    maxLines: 4,
                    prefixIcon: Icons.notes_rounded,
                  ),
                  const SizedBox(height: AppSpacing.md),
                  AppTextField(
                    label: 'Short professional description',
                    controller: _shortDescription,
                    maxLines: 2,
                    prefixIcon: Icons.short_text_rounded,
                  ),
                  const SizedBox(height: AppSpacing.md),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: AppTextField(
                          label: 'Opening hours',
                          controller: _openingHours,
                          prefixIcon: Icons.schedule_outlined,
                        ),
                      ),
                      const SizedBox(width: 8),
                      PopupMenuButton<String>(
                        tooltip: 'Quick fill',
                        icon: const Icon(Icons.arrow_drop_down_circle_outlined),
                        onSelected: (preset) => setState(() => _openingHours.text = preset),
                        itemBuilder: (context) => openingHoursPresets
                            .map((p) => PopupMenuItem(value: p, child: Text(p, style: const TextStyle(fontSize: 13))))
                            .toList(),
                      ),
                    ],
                  ),

                  _sectionHeader(context, 'Company details'),
                  AppTextField(
                    label: 'Registered company name',
                    controller: _registeredCompanyName,
                    prefixIcon: Icons.business_outlined,
                  ),
                  const SizedBox(height: AppSpacing.md),
                  AppTextField(
                    label: 'Ofsted registration number',
                    controller: _ofstedRegNumber,
                    prefixIcon: Icons.badge_outlined,
                  ),
                  const SizedBox(height: AppSpacing.md),
                  OutlinedButton.icon(
                    onPressed: _pickYearEstablished,
                    icon: const Icon(Icons.calendar_today_outlined),
                    label: Text(_yearEstablishedValue == null
                        ? 'Set year established'
                        : 'Established in $_yearEstablishedValue'),
                  ),
                  const SizedBox(height: AppSpacing.md),
                  AppTextField(
                    label: 'Website',
                    controller: _website,
                    prefixIcon: Icons.language_outlined,
                  ),
                  const SizedBox(height: AppSpacing.md),
                  AppTextField(
                    label: 'Contact email',
                    controller: _email,
                    prefixIcon: Icons.email_outlined,
                  ),
                  const SizedBox(height: AppSpacing.lg),
                  Text('Nursery type', style: Theme.of(context).textTheme.labelLarge),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: nurseryTypeOptions.map((type) {
                      return ChoiceChip(
                        label: Text(nurseryTypeLabel(type)),
                        selected: type == _nurseryType,
                        onSelected: (_) => setState(() => _nurseryType = type),
                      );
                    }).toList(),
                  ),

                  _sectionHeader(context, 'Ofsted rating'),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: OfstedRating.values.map((rating) {
                      return ChoiceChip(
                        label: Text(ofstedRatingLabel(rating)),
                        selected: rating == _ofsted,
                        onSelected: (_) => setState(() => _ofsted = rating),
                      );
                    }).toList(),
                  ),

                  _sectionHeader(context, 'Facilities'),
                  ChipMultiSelect(
                    options: nurseryFacilityOptions,
                    selected: _facilities,
                    onChanged: (v) => setState(() => _facilities = v),
                    allowCustom: true,
                  ),

                  _sectionHeader(context, 'Nursery photos gallery'),
                  if (_photos.isNotEmpty)
                    SizedBox(
                      height: 100,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        itemCount: _photos.length,
                        separatorBuilder: (_, _) => const SizedBox(width: 8),
                        itemBuilder: (context, i) => Stack(
                          children: [
                            ClipRRect(
                              borderRadius: BorderRadius.circular(AppRadius.md),
                              child: Image.network(
                                _photos[i],
                                width: 120,
                                height: 100,
                                fit: BoxFit.cover,
                                errorBuilder: (_, _, _) => Container(
                                  width: 120,
                                  height: 100,
                                  color: const Color(0xFFF1F5F9),
                                  child: const Center(
                                    child: Icon(Icons.broken_image_outlined, color: Color(0xFF94A3B8)),
                                  ),
                                ),
                              ),
                            ),
                            Positioned(
                              top: 4,
                              right: 4,
                              child: GestureDetector(
                                onTap: () => setState(() => _photos.removeAt(i)),
                                child: Container(
                                  padding: const EdgeInsets.all(4),
                                  decoration: const BoxDecoration(color: Colors.black54, shape: BoxShape.circle),
                                  child: const Icon(Icons.close, size: 14, color: Colors.white),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    onPressed: (_loading || _photos.length >= _maxNurseryPhotos) ? null : _addNurseryPhoto,
                    icon: const Icon(Icons.add_a_photo_outlined),
                    label: Text(_photos.length >= _maxNurseryPhotos
                        ? 'Maximum $_maxNurseryPhotos photos reached'
                        : 'Add nursery photo (${_photos.length}/$_maxNurseryPhotos)'),
                  ),
                ] else ...[
                  LabeledAutocompleteField(
                    label: 'City',
                    controller: _city,
                    options: ukCities,
                    prefixIcon: Icons.location_city_outlined,
                  ),
                  const SizedBox(height: AppSpacing.md),
                  AppTextField(
                    label: 'Age (optional)',
                    controller: _ageController,
                    keyboardType: TextInputType.number,
                    prefixIcon: Icons.cake_outlined,
                    inputFormatters: [
                      FilteringTextInputFormatter.digitsOnly,
                      LengthLimitingTextInputFormatter(2),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.md),
                  AppTextField(label: 'About me', controller: _bio, maxLines: 3),
                  const SizedBox(height: AppSpacing.md),
                  AppTextField(
                    label: 'Professional summary',
                    controller: _professionalSummary,
                    maxLines: 3,
                    prefixIcon: Icons.description_outlined,
                  ),

                  _sectionHeader(context, 'Distance willing to travel'),
                  Row(
                    children: [
                      Expanded(
                        child: Slider(
                          value: _travelDistanceMiles.toDouble(),
                          min: 1,
                          max: 50,
                          divisions: 49,
                          label: '$_travelDistanceMiles mi',
                          onChanged: (v) => setState(() => _travelDistanceMiles = v.round()),
                        ),
                      ),
                      SizedBox(width: 56, child: Text('$_travelDistanceMiles mi', textAlign: TextAlign.end)),
                    ],
                  ),

                  _sectionHeader(context, 'Languages spoken'),
                  ChipMultiSelect(
                    options: commonLanguageOptions,
                    selected: _languages,
                    onChanged: (v) => setState(() => _languages = v),
                    allowCustom: true,
                  ),

                  _sectionHeader(context, 'Years of experience'),
                  NumberStepper(
                    value: _yearsExperience,
                    max: 60,
                    suffix: _yearsExperience == 1 ? 'year' : 'years',
                    onChanged: (v) => setState(() => _yearsExperience = v),
                  ),

                  _sectionHeader(context, 'Qualification level'),
                  Wrap(
                    spacing: 8,
                    children: QualificationLevel.values.map((level) {
                      return ChoiceChip(
                        label: Text(qualificationLevelLabel(level)),
                        selected: level == _qualification,
                        onSelected: (_) => setState(() => _qualification = level),
                      );
                    }).toList(),
                  ),

                  _sectionHeader(context, 'Qualifications & certifications'),
                  ChipMultiSelect(
                    options: staffQualificationOptions,
                    selected: _qualifications,
                    onChanged: (v) => setState(() => _qualifications = v),
                    allowCustom: true,
                  ),

                  _sectionHeader(context, 'Skills'),
                  ChipMultiSelect(
                    options: staffSkillOptions,
                    selected: _skills,
                    onChanged: (v) => setState(() => _skills = v),
                    allowCustom: true,
                  ),

                  _sectionHeader(context, 'Availability — days'),
                  ChipMultiSelect(
                    options: availabilityDayOptions,
                    selected: _availabilityDays,
                    onChanged: (v) => setState(() => _availabilityDays = v),
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  Text('Availability — times', style: Theme.of(context).textTheme.labelLarge),
                  const SizedBox(height: 8),
                  ChipMultiSelect(
                    options: availabilityShiftOptions,
                    selected: _availabilityShifts,
                    onChanged: (v) => setState(() => _availabilityShifts = v),
                  ),

                  _sectionHeader(context, 'DBS'),
                  AppTextField(
                    label: 'DBS certificate number',
                    controller: _dbsCertificateNumber,
                    prefixIcon: Icons.verified_user_outlined,
                  ),
                  const SizedBox(height: AppSpacing.md),
                  OutlinedButton.icon(
                    onPressed: _pickDbsExpiryDate,
                    icon: const Icon(Icons.event_outlined),
                    label: Text(_dbsExpiryDate == null
                        ? 'Set DBS expiry date'
                        : 'Expires ${_dbsExpiryDate!.day}/${_dbsExpiryDate!.month}/${_dbsExpiryDate!.year}'),
                  ),

                  _sectionHeader(context, 'Right to work'),
                  LabeledAutocompleteField(
                    label: 'Nationality',
                    controller: _nationality,
                    options: nationalities,
                    prefixIcon: Icons.flag_outlined,
                  ),
                  const SizedBox(height: AppSpacing.lg),
                  Text('Visa status', style: Theme.of(context).textTheme.labelLarge),
                  const SizedBox(height: 8),
                  ChipOrOtherSelect(
                    options: visaStatusOptions,
                    value: _visaStatus,
                    onChanged: (v) => setState(() => _visaStatus = v),
                  ),
                  const SizedBox(height: AppSpacing.lg),
                  Text('Right to work status', style: Theme.of(context).textTheme.labelLarge),
                  const SizedBox(height: 8),
                  ChipOrOtherSelect(
                    options: rightToWorkStatusOptions,
                    value: _rightToWorkStatus,
                    onChanged: (v) => setState(() => _rightToWorkStatus = v),
                  ),
                ],
                const SizedBox(height: AppSpacing.xl),
                PrimaryButton(
                  label: 'Save changes',
                  loading: _loading,
                  onPressed: _phoneValid ? () => _save(profile.role) : null,
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _LocationStatus extends ConsumerWidget {
  const _LocationStatus({required this.lat, required this.lng});
  final double lat;
  final double lng;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final placeAsync = ref.watch(reverseGeocodeProvider((lat, lng)));
    return Row(
      children: [
        Icon(Icons.place_rounded, size: 16, color: AppColors.mint),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            placeAsync.when(skipLoadingOnRefresh: true,
              data: (place) => place != null ? 'Location set — $place' : 'Location set',
              loading: () => 'Location set — resolving area…',
              error: (_, _) => 'Location set',
            ),
            style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
          ),
        ),
      ],
    );
  }
}
