/// Pure client-side validators for the owner "Payments & Settlements" setup.
///
/// The backend remains authoritative and must validate every field again.
class OwnerPaymentValidation {
  OwnerPaymentValidation._();

  /// RBI IFSC: 4 letters, a literal 0, then 6 alphanumerics.
  static final RegExp ifsc = RegExp(r'^[A-Z]{4}0[A-Z0-9]{6}$');
  static final RegExp email = RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$');
  static final RegExp accountNumber = RegExp(r'^\d{9,18}$');
  static final RegExp mobile = RegExp(r'^[6-9]\d{9}$');
  static final RegExp pan = RegExp(r'^[A-Z]{5}[0-9]{4}[A-Z]$');

  static const List<String> accountTypes = [
    'INDIVIDUAL',
    'PROPRIETOR',
    'COMPANY',
  ];

  /// Values used by the Owner Payment Setup business-type dropdown.
  static const List<String> businessTypes = [
    'individual',
    'proprietorship',
    'partnership',
    'private_limited',
    'public_limited',
    'llp',
    'trust',
    'society',
    'ngo',
    'not_yet_registered',
  ];

  static String accountTypeLabel(String type) => switch (type) {
        'INDIVIDUAL' => 'Individual',
        'PROPRIETOR' => 'Proprietor',
        'COMPANY' => 'Company / Business',
        _ => type,
      };

  static String businessTypeLabel(String type) => switch (type) {
        'individual' => 'Individual',
        'proprietorship' => 'Proprietorship',
        'partnership' => 'Partnership',
        'private_limited' => 'Private Limited',
        'public_limited' => 'Public Limited',
        'llp' => 'Limited Liability Partnership (LLP)',
        'trust' => 'Trust',
        'society' => 'Society',
        'ngo' => 'NGO',
        'not_yet_registered' => 'Not Yet Registered',
        _ => type,
      };

  static String? validateBusinessType(String? value) {
    final v = (value ?? '').trim().toLowerCase();
    if (v.isEmpty) return 'Select a business type.';
    if (!businessTypes.contains(v)) return 'Select a valid business type.';
    return null;
  }

  static String? validateRazorpayTerms(bool accepted) {
    if (!accepted) {
      return 'Please accept the Razorpay Route terms to continue.';
    }
    return null;
  }

  static String? validateLegalPan(String? value, {bool required = false}) {
    final v = (value ?? '').trim().toUpperCase();
    if (v.isEmpty) {
      return required ? 'PAN number is required.' : null;
    }
    if (!pan.hasMatch(v)) return 'Enter a valid PAN (e.g. ABCDE1234F).';
    return null;
  }

  /// Business types whose Razorpay Linked Account needs the ENTITY's PAN
  /// (4th character C, H, F, A, T, B, J, G or L).
  static const Set<String> entityBusinessTypes = {
    'partnership',
    'private_limited',
    'public_limited',
    'llp',
    'trust',
    'society',
    'ngo',
  };

  /// Whether the Business PAN field applies to [businessType].
  static bool businessPanApplies(String businessType) =>
      businessType != 'individual' && businessType != 'not_yet_registered';

  /// Business PAN: required (entity PAN) for companies / firms / trusts,
  /// optional for a proprietorship, unused for individuals.
  static String? validateBusinessPan(String? value, String businessType) {
    final v = (value ?? '').trim().toUpperCase();
    final entity = entityBusinessTypes.contains(businessType);
    if (v.isEmpty) return entity ? 'Business PAN is required.' : null;
    if (!pan.hasMatch(v)) return 'Enter a valid PAN (e.g. AAACA1234C).';
    if (entity && !'CHFATBJGL'.contains(v[3])) {
      return 'Enter the PAN of the business entity, not a personal PAN.';
    }
    return null;
  }

  /// Personal PAN of the owner / authorised signatory (Razorpay stakeholder
  /// KYC): the 4th character must be P. Optional only when one is on file.
  static String? validateStakeholderPan(String? value, {bool onFile = false}) {
    final v = (value ?? '').trim().toUpperCase();
    if (v.isEmpty) return onFile ? null : 'Personal PAN is required.';
    if (!pan.hasMatch(v)) return 'Enter a valid PAN (e.g. ABCPD1234E).';
    if (v[3] != 'P') {
      return 'Enter a personal PAN (the 4th character must be P).';
    }
    return null;
  }

  static String? validateStakeholderName(String? value) {
    final v = (value ?? '').trim();
    if (v.isEmpty) return 'Enter the name exactly as printed on the PAN.';
    if (v.length < 2) return 'Enter the full name as printed on the PAN.';
    return null;
  }

  static String? validateLegalName(String? value) {
    final v = (value ?? '').trim();
    if (v.isEmpty) return 'Legal account holder name is required.';
    if (v.length < 2) return 'Enter the full legal name.';
    // Razorpay accepts 4-200 letters, digits and spaces.
    final letters = v.replaceAll(RegExp(r'[^A-Za-z0-9]'), '');
    if (letters.length < 4) {
      return 'The legal name needs at least 4 letters or digits.';
    }
    return null;
  }

  /// Address line: required [line1] up to 100 characters (Razorpay limit).
  static String? validateAddressLine(String? value, {bool required = true}) {
    final v = (value ?? '').trim();
    if (v.isEmpty) return required ? 'Enter Address Line 1' : null;
    if (v.length > 100) return 'Use at most 100 characters per line.';
    return null;
  }

  static String? validatePinCode(String? value) {
    final v = (value ?? '').trim();
    if (v.isEmpty) return 'Enter PIN Code';
    if (!RegExp(r'^\d{6}$').hasMatch(v)) return 'Enter a 6-digit PIN code.';
    return null;
  }

  static String? validateState(String? value) {
    final v = (value ?? '').trim();
    if (v.isEmpty) return 'Enter State';
    if (v.length < 2 || v.length > 32) return 'Enter a valid state name.';
    return null;
  }

  /// Razorpay stakeholder residential street must be 10-255 characters.
  static String? validateResidentialStreet(String line1, String line2) {
    final street = [line1.trim(), line2.trim()]
        .where((s) => s.isNotEmpty)
        .join(', ');
    if (street.length < 10) {
      return 'Enter the full residential street address (10+ characters).';
    }
    return null;
  }

  static String? validateAccountType(String? value) {
    final v = (value ?? '').trim().toUpperCase();
    if (v.isEmpty) return 'Select an account type.';
    if (!accountTypes.contains(v)) return 'Select a valid account type.';
    return null;
  }

  static String? validateMobile(String? value) {
    final v = (value ?? '').replaceAll(RegExp(r'\s|-'), '');
    if (v.isEmpty) return 'Mobile number is required.';
    if (!mobile.hasMatch(v)) return 'Enter a valid 10-digit mobile number.';
    return null;
  }

  static String? validateEmail(String? value) {
    final v = (value ?? '').trim();
    if (v.isEmpty) return 'Email is required.';
    if (!email.hasMatch(v)) return 'Enter a valid email address.';
    return null;
  }

  static String? validateAccountHolderName(String? value) {
    final v = (value ?? '').trim();
    if (v.isEmpty) return 'Bank account holder name is required.';
    if (v.length < 2) return 'Enter the full account holder name.';
    return null;
  }

  static String? validateAccountNumber(String? value) {
    final v = (value ?? '').replaceAll(RegExp(r'\s|-'), '');
    if (v.isEmpty) return 'Bank account number is required.';
    if (!accountNumber.hasMatch(v)) {
      return 'Enter a valid bank account number (9-18 digits).';
    }
    return null;
  }

  static String? validateConfirmAccountNumber(String? value, String original) {
    final v = (value ?? '').replaceAll(RegExp(r'\s|-'), '');
    if (v.isEmpty) return 'Please confirm the bank account number.';
    if (v != original.replaceAll(RegExp(r'\s|-'), '')) {
      return 'Bank account numbers do not match.';
    }
    return null;
  }

  static String? validateIfsc(String? value) {
    final v = (value ?? '').trim().toUpperCase().replaceAll(' ', '');
    if (v.isEmpty) return 'IFSC code is required.';
    if (!ifsc.hasMatch(v)) return 'Enter a valid IFSC (e.g. HDFC0001234).';
    return null;
  }

  static String? validateConsent(bool accepted) {
    if (!accepted) return 'Please accept the settlement terms to continue.';
    return null;
  }

  /// Last four digits of an already-validated account number.
  static String last4(String accountNumber) {
    final v = accountNumber.replaceAll(RegExp(r'\s|-'), '');
    if (v.length <= 4) return v;
    return v.substring(v.length - 4);
  }
}
