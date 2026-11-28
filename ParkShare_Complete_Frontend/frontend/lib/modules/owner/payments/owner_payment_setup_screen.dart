import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/constants/app_colors.dart';
import '../../../core/network/error_messages.dart';
import '../../../modules/auth/providers/auth_provider.dart';
import '../../../modules/owner/providers/owner_payments_provider.dart';
import '../../../shared/models/owner_payment_info.dart';
import '../../../shared/utils/owner_payment_validation.dart';
import '../../../shared/widgets/custom_text_field.dart';
import '../../../shared/widgets/primary_button.dart';
import '../../../shared/widgets/responsive/responsive_layout.dart';

/// Owner "Set Up Payment Account" form.
///
/// Collects the legal identity, owner KYC (personal PAN) and bank details that
/// Razorpay Route needs to create the owner's Linked Account. The full account
/// number, IFSC and PAN are sent once to the backend, which encrypts them,
/// submits them to Razorpay and returns only masked values — nothing here is
/// written to device storage.
///
/// Security: the owner id is never entered or sent. The backend derives it from
/// the JWT, so this screen can only ever edit the signed-in owner's setup.
class OwnerPaymentSetupScreen extends StatefulWidget {
  const OwnerPaymentSetupScreen({super.key});

  @override
  State<OwnerPaymentSetupScreen> createState() =>
      _OwnerPaymentSetupScreenState();
}

class _OwnerPaymentSetupScreenState extends State<OwnerPaymentSetupScreen> {
  final _formKey = GlobalKey<FormState>();

  final _legalName = TextEditingController();
  final _pan = TextEditingController();
  final _stakeholderName = TextEditingController();
  final _stakeholderPan = TextEditingController();
  final _mobile = TextEditingController();
  final _email = TextEditingController();
  final _holder = TextEditingController();
  final _accountNumber = TextEditingController();
  final _confirmAccountNumber = TextEditingController();
  final _ifsc = TextEditingController();
  final _registeredAddress = _AddressControllers();
  final _operatingAddress = _AddressControllers();
  final _residentialAddress = _AddressControllers();
  bool _operatingSameAsRegistered = false;

  String _accountType = OwnerPaymentValidation.accountTypes.first;
  String _businessType = 'individual';
  bool _consent = false;
  bool _razorpayTermsAccepted = false;
  bool _razorpayTermsError = false;
  bool _consentError = false;
  bool _prefilled = false;
  bool _stakeholderPanOnFile = false;
  String _stakeholderPanMasked = '';

  @override
  void initState() {
    super.initState();
    // Re-loading an existing (masked) account cannot refill the full number, so
    // only identity/contact fields are prefilled for an update.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _prefilled) return;
      _prefilled = true;
      final auth = context.read<AuthProvider>();
      final user = auth.user;
      if (user != null) {
        _email.text = user.email;
        _mobile.text = user.phone ?? '';
      }
      final account = context.read<OwnerPaymentsProvider>().account;
      if (account != null) {
        _legalName.text = account.legalName.isNotEmpty
            ? account.legalName
            : account.accountHolderName;
        _holder.text = account.accountHolderName;
        _stakeholderName.text = account.stakeholderName.isNotEmpty
            ? account.stakeholderName
            : _legalName.text;
        _stakeholderPanOnFile = account.stakeholderPanOnFile;
        _stakeholderPanMasked = account.stakeholderPanMasked;
        _fillAddress(_registeredAddress, account.registeredAddress);
        _fillAddress(_operatingAddress, account.operatingAddress);
        _fillAddress(_residentialAddress, account.residentialAddress);
        if (OwnerPaymentValidation.businessTypes.contains(
          account.businessType,
        )) {
          _businessType = account.businessType;
        }
        if (OwnerPaymentValidation.accountTypes.contains(account.accountType)) {
          _accountType = account.accountType;
        }
        // Saved contact details win over the login profile: Razorpay keeps the
        // email the Linked Account was created with.
        if (account.contactEmail.isNotEmpty) _email.text = account.contactEmail;
        if (account.contactMobile.isNotEmpty) {
          _mobile.text = account.contactMobile;
        }
        _consent = account.setupCompleted;
        setState(() {});
      }
    });
  }

  @override
  void dispose() {
    _legalName.dispose();
    _pan.dispose();
    _stakeholderName.dispose();
    _stakeholderPan.dispose();
    _mobile.dispose();
    _email.dispose();
    _holder.dispose();
    _accountNumber.dispose();
    _confirmAccountNumber.dispose();
    _ifsc.dispose();
    _registeredAddress.dispose();
    _operatingAddress.dispose();
    _residentialAddress.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final formOk = _formKey.currentState?.validate() ?? false;
    final consentOk = OwnerPaymentValidation.validateConsent(_consent) == null;
    final razorpayTermsOk =
        OwnerPaymentValidation.validateRazorpayTerms(_razorpayTermsAccepted) == null;
    setState(() {
      _consentError = !consentOk;
      _razorpayTermsError = !razorpayTermsOk;
    });
    if (!formOk || !consentOk || !razorpayTermsOk) return;

    final provider = context.read<OwnerPaymentsProvider>();
    if (provider.saving) return;

    final token = context.read<AuthProvider>().accessToken ?? '';
    final error = await provider.save(
      token: token,
      input: OwnerPaymentAccountInput(
        legalName: _legalName.text.trim(),
        accountType: _accountType,
        businessType: _businessType,
        legalPan: OwnerPaymentValidation.businessPanApplies(_businessType)
            ? _pan.text.trim().toUpperCase()
            : '',
        razorpayTncAccepted: _razorpayTermsAccepted,
        stakeholderName: _stakeholderName.text.trim().isEmpty
            ? _legalName.text.trim()
            : _stakeholderName.text.trim(),
        stakeholderPan: _stakeholderPan.text.trim().toUpperCase(),
        mobile: _mobile.text.trim(),
        email: _email.text.trim(),
        accountHolderName: _holder.text.trim(),
        bankAccountNumber: _accountNumber.text.trim(),
        confirmBankAccountNumber: _confirmAccountNumber.text.trim(),
        ifscCode: _ifsc.text.trim().toUpperCase(),
        consent: _consent,
        registeredAddress: _registeredAddress.toJson(),
        operatingAddress: _operatingSameAsRegistered
            ? _registeredAddress.toJson()
            : _operatingAddress.toJson(),
        operatingSameAsRegistered: _operatingSameAsRegistered,
        residentialAddress: _residentialAddress.toJson(),
      ),
    );

    if (!mounted) return;
    if (error != null) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(error)));
      return;
    }

    final saved = provider.account;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(_savedMessage(saved))),
      );
    // When Razorpay needs a correction, stay on the form: the banner above
    // shows exactly what to fix and the owner can resubmit immediately.
    if (saved != null && (saved.needsAction || saved.isFailed)) return;
    Navigator.of(context).pop(true);
  }

  /// Post-save message derived ONLY from the status the backend reported
  /// (which it read from Razorpay). Never claims verification by itself.
  static String _savedMessage(OwnerPaymentAccount? account) {
    final status = account?.onboardingStatus ?? OwnerPaymentAccount.pending;
    final providerMessage = account?.onboarding.actionMessage;
    switch (status) {
      case OwnerPaymentAccount.verified:
        return 'Details saved. Razorpay has verified your account.';
      case OwnerPaymentAccount.actionRequired:
      case OwnerPaymentAccount.failed:
      case OwnerPaymentAccount.rejected:
        return providerMessage ??
            'Details saved, but Razorpay needs attention. Open Payments for '
                'details.';
      case OwnerPaymentAccount.underReview:
        return 'Details saved. Razorpay is reviewing your account.';
      default:
        return 'Details saved. Payouts start once Razorpay verifies your '
            'account.';
    }
  }

  @override
  Widget build(BuildContext context) {
    final payments = context.watch<OwnerPaymentsProvider>();
    final saving = payments.saving;
    final account = payments.account;

    return Scaffold(
      appBar: AppBar(title: const Text('Payments & Settlements')),
      body: SafeArea(
        child: ConstrainedContent(
          maxWidth: ResponsiveLayout.formMaxWidth,
          child: Form(
            key: _formKey,
            child: ListView(
              padding: const EdgeInsets.all(20),
              children: [
                const Text(
                  'Payment Account',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 4),
                const Text(
                  'To receive earnings from ParkShare, complete your payment '
                  'account setup. Your details are verified by Razorpay, our '
                  'payment partner.',
                  style: TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 13,
                  ),
                ),
                if (account != null && !account.isNotStarted) ...[
                  const SizedBox(height: 12),
                  _ProviderStatusBanner(account: account),
                ],
                const SizedBox(height: 20),
                CustomTextField(
                  key: const Key('payment-legal-name'),
                  controller: _legalName,
                  label: 'Legal Name / Account Holder Name',
                  hint: 'As per your bank / business records',
                  prefixIcon: Icons.badge_outlined,
                  enabled: !saving,
                  textInputAction: TextInputAction.next,
                  validator: OwnerPaymentValidation.validateLegalName,
                ),
                const SizedBox(height: 14),
                _AccountTypeDropdown(
                  value: _accountType,
                  enabled: !saving,
                  onChanged: (v) => setState(() => _accountType = v),
                ),
                const SizedBox(height: 14),
                _BusinessTypeDropdown(
                  value: _businessType,
                  enabled: !saving && account?.identityLocked != true,
                  onChanged: (v) => setState(() {
                    _businessType = v;
                    _pan.clear();
                  }),
                ),
                if (OwnerPaymentValidation.businessPanApplies(
                  _businessType,
                )) ...[
                  const SizedBox(height: 14),
                  CustomTextField(
                    key: const Key('payment-business-pan'),
                    controller: _pan,
                    label: OwnerPaymentValidation.entityBusinessTypes
                            .contains(_businessType)
                        ? 'Business PAN'
                        : 'Business PAN (optional)',
                    hint: account?.businessPanOnFile == true
                        ? 'On file - leave blank to keep'
                        : 'AAACA1234C',
                    prefixIcon: Icons.badge_outlined,
                    enabled: !saving,
                    validator: (value) {
                      if ((value ?? '').trim().isEmpty &&
                          account?.businessPanOnFile == true) {
                        return null;
                      }
                      return OwnerPaymentValidation.validateBusinessPan(
                        value,
                        _businessType,
                      );
                    },
                  ),
                ],
                const SizedBox(height: 14),
                CustomTextField(
                  key: const Key('payment-stakeholder-name'),
                  controller: _stakeholderName,
                  label: 'Owner / Signatory Name (as on PAN)',
                  hint: 'Exactly as printed on the PAN card',
                  prefixIcon: Icons.person_pin_outlined,
                  enabled: !saving,
                  textInputAction: TextInputAction.next,
                  validator: OwnerPaymentValidation.validateStakeholderName,
                ),
                const SizedBox(height: 14),
                CustomTextField(
                  key: const Key('payment-stakeholder-pan'),
                  controller: _stakeholderPan,
                  label: 'Owner Personal PAN',
                  hint: _stakeholderPanOnFile
                      ? 'On file ($_stakeholderPanMasked) - leave blank to keep'
                      : 'ABCPD1234E',
                  helper: 'Required by Razorpay to verify the person receiving '
                      'payouts. Stored encrypted; never shown in full.',
                  prefixIcon: Icons.verified_user_outlined,
                  enabled: !saving,
                  textInputAction: TextInputAction.next,
                  validator: (v) => OwnerPaymentValidation.validateStakeholderPan(
                    v,
                    onFile: _stakeholderPanOnFile,
                  ),
                ),
                const SizedBox(height: 14),
                CustomTextField(
                  key: const Key('payment-mobile'),
                  controller: _mobile,
                  label: 'Mobile Number',
                  hint: '10-digit mobile number',
                  prefixIcon: Icons.phone_outlined,
                  keyboardType: TextInputType.phone,
                  enabled: !saving,
                  textInputAction: TextInputAction.next,
                  validator: OwnerPaymentValidation.validateMobile,
                ),
                const SizedBox(height: 14),
                CustomTextField(
                  key: const Key('payment-email'),
                  controller: _email,
                  label: 'Email',
                  hint: 'you@example.com',
                  prefixIcon: Icons.email_outlined,
                  keyboardType: TextInputType.emailAddress,
                  enabled: !saving && account?.identityLocked != true,
                  textInputAction: TextInputAction.next,
                  validator: OwnerPaymentValidation.validateEmail,
                ),
                const SizedBox(height: 24),
                _AddressSection(
                  keyPrefix: 'registered',
                  title: 'Business Registered Address',
                  controllers: _registeredAddress,
                  enabled: !saving,
                ),
                const SizedBox(height: 18),
                _AddressSection(
                  keyPrefix: 'operating',
                  title: 'Business Operating Address',
                  controllers: _operatingAddress,
                  enabled: !saving && !_operatingSameAsRegistered,
                  sameAsRegistered: _operatingSameAsRegistered,
                  onSameAsRegisteredChanged: (v) => setState(() {
                    _operatingSameAsRegistered = v;
                  }),
                ),
                const SizedBox(height: 18),
                _AddressSection(
                  keyPrefix: 'residential',
                  title: 'Owner Residential Address',
                  controllers: _residentialAddress,
                  enabled: !saving,
                  residential: true,
                ),
                const SizedBox(height: 24),
                const Text(
                  'Bank Details',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 12),
                CustomTextField(
                  key: const Key('payment-holder'),
                  controller: _holder,
                  label: 'Bank Account Holder Name',
                  prefixIcon: Icons.person_outline,
                  enabled: !saving,
                  textInputAction: TextInputAction.next,
                  validator: OwnerPaymentValidation.validateAccountHolderName,
                ),
                const SizedBox(height: 14),
                CustomTextField(
                  key: const Key('payment-account-number'),
                  controller: _accountNumber,
                  label: 'Bank Account Number',
                  keyboardType: TextInputType.number,
                  prefixIcon: Icons.account_balance_outlined,
                  enabled: !saving,
                  textInputAction: TextInputAction.next,
                  validator: OwnerPaymentValidation.validateAccountNumber,
                ),
                const SizedBox(height: 14),
                CustomTextField(
                  key: const Key('payment-confirm-account-number'),
                  controller: _confirmAccountNumber,
                  label: 'Confirm Bank Account Number',
                  keyboardType: TextInputType.number,
                  prefixIcon: Icons.check_circle_outline,
                  enabled: !saving,
                  textInputAction: TextInputAction.next,
                  validator: (v) =>
                      OwnerPaymentValidation.validateConfirmAccountNumber(
                        v,
                        _accountNumber.text,
                      ),
                ),
                const SizedBox(height: 14),
                CustomTextField(
                  key: const Key('payment-ifsc'),
                  controller: _ifsc,
                  label: 'IFSC Code',
                  hint: 'e.g. HDFC0001234',
                  prefixIcon: Icons.pin_outlined,
                  enabled: !saving,
                  textInputAction: TextInputAction.done,
                  onSubmitted: _submit,
                  validator: OwnerPaymentValidation.validateIfsc,
                ),
                const SizedBox(height: 16),
                _RazorpayTermsRow(
                  key: const Key('payment-route-terms'),
                  value: _razorpayTermsAccepted,
                  enabled: !saving,
                  showError: _razorpayTermsError,
                  onChanged: (v) => setState(() {
                    _razorpayTermsAccepted = v;
                    if (v) _razorpayTermsError = false;
                  }),
                ),
                const SizedBox(height: 12),
                _ConsentRow(
                  key: const Key('payment-consent'),
                  value: _consent,
                  enabled: !saving,
                  showError: _consentError,
                  onChanged: (v) => setState(() {
                    _consent = v;
                    if (v) _consentError = false;
                  }),
                ),
                const SizedBox(height: 8),
                const Text(
                  'Your bank details are private. They are never shown to '
                  'vehicle users and are used only to settle your earnings.',
                  style: TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 12,
                  ),
                ),
                const SizedBox(height: 24),
                PrimaryButton(
                  key: const Key('payment-save'),
                  label: 'Save Payment Account',
                  icon: Icons.lock_outline,
                  loading: saving,
                  backgroundColor: AppColors.ownerPrimary,
                  onPressed: saving ? null : _submit,
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _AccountTypeDropdown extends StatelessWidget {
  final String value;
  final bool enabled;
  final ValueChanged<String> onChanged;

  const _AccountTypeDropdown({
    required this.value,
    required this.enabled,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return DropdownButtonFormField<String>(
      // Keyed by value so a prefilled value (set after the first frame) is
      // actually shown: FormField only reads initialValue once.
      key: ValueKey('payment-account-type-$value'),
      initialValue: value,
      // Long labels (e.g. "Limited Liability Partnership (LLP)") must shrink
      // to the field width instead of overflowing on narrow phones.
      isExpanded: true,
      decoration: InputDecoration(
        labelText: 'Account Type',
        prefixIcon: const Icon(Icons.category_outlined),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
      ),
      items: [
        for (final type in OwnerPaymentValidation.accountTypes)
          DropdownMenuItem(
            value: type,
            child: Text(
              OwnerPaymentValidation.accountTypeLabel(type),
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
      onChanged: enabled ? (v) => onChanged(v ?? value) : null,
    );
  }
}

class _BusinessTypeDropdown extends StatelessWidget {
  final String value;
  final bool enabled;
  final ValueChanged<String> onChanged;

  const _BusinessTypeDropdown({
    required this.value,
    required this.enabled,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return DropdownButtonFormField<String>(
      // Keyed by value so a prefilled value (set after the first frame) is
      // actually shown: FormField only reads initialValue once.
      key: ValueKey('payment-business-type-$value'),
      initialValue: value,
      // Long labels (e.g. "Limited Liability Partnership (LLP)") must shrink
      // to the field width instead of overflowing on narrow phones.
      isExpanded: true,
      decoration: InputDecoration(
        labelText: 'Razorpay Business Type',
        prefixIcon: const Icon(Icons.business_outlined),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
      ),
      validator: OwnerPaymentValidation.validateBusinessType,
      items: [
        for (final type in OwnerPaymentValidation.businessTypes)
          DropdownMenuItem(
            value: type,
            child: Text(
              OwnerPaymentValidation.businessTypeLabel(type),
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
      onChanged: enabled ? (v) => onChanged(v ?? value) : null,
    );
  }
}

class _RazorpayTermsRow extends StatelessWidget {
  final bool value;
  final bool enabled;
  final bool showError;
  final ValueChanged<bool> onChanged;

  const _RazorpayTermsRow({
    super.key,
    required this.value,
    required this.enabled,
    required this.showError,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkWell(
          onTap: enabled ? () => onChanged(!value) : null,
          borderRadius: BorderRadius.circular(8),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Checkbox(
                  value: value,
                  onChanged: enabled ? (v) => onChanged(v ?? false) : null,
                  activeColor: AppColors.ownerPrimary,
                ),
                const SizedBox(width: 4),
                const Expanded(
                  child: Padding(
                    padding: EdgeInsets.only(top: 12),
                    child: Text(
                      'I have read and agree to the Razorpay Route terms and conditions.',
                      style: TextStyle(fontSize: 13),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        if (showError)
          const Padding(
            padding: EdgeInsets.only(left: 12, top: 2),
            child: Text(
              'Please accept Razorpay terms to continue.',
              style: TextStyle(color: AppColors.error, fontSize: 12),
            ),
          ),
      ],
    );
  }
}

class _ConsentRow extends StatelessWidget {
  final bool value;
  final bool enabled;
  final bool showError;
  final ValueChanged<bool> onChanged;

  const _ConsentRow({
    super.key,
    required this.value,
    required this.enabled,
    required this.showError,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkWell(
          onTap: enabled ? () => onChanged(!value) : null,
          borderRadius: BorderRadius.circular(8),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Checkbox(
                  value: value,
                  onChanged: enabled ? (v) => onChanged(v ?? false) : null,
                  activeColor: AppColors.ownerPrimary,
                ),
                const SizedBox(width: 4),
                const Expanded(
                  child: Padding(
                    padding: EdgeInsets.only(top: 12),
                    child: Text(
                      'I agree to receive ParkShare booking settlements through '
                      'the payment provider and agree to the applicable '
                      'settlement terms.',
                      style: TextStyle(fontSize: 13),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        if (showError)
          Padding(
            padding: const EdgeInsets.only(left: 12, top: 2),
            child: Text(
              OwnerPaymentValidation.validateConsent(false) ??
                  ErrorMessages.generic,
              style: const TextStyle(color: AppColors.error, fontSize: 12),
            ),
          ),
      ],
    );
  }
}


class _AddressControllers {
  final line1 = TextEditingController();
  final line2 = TextEditingController();
  final city = TextEditingController();
  final state = TextEditingController();
  final pinCode = TextEditingController();
  final country = TextEditingController(text: 'India');

  Map<String, String> toJson() => {
    'line1': line1.text.trim(),
    'line2': line2.text.trim(),
    'city': city.text.trim(),
    'state': state.text.trim(),
    'pinCode': pinCode.text.trim(),
    'country': country.text.trim(),
  };

  void dispose() {
    line1.dispose(); line2.dispose(); city.dispose();
    state.dispose(); pinCode.dispose(); country.dispose();
  }
}

class _AddressSection extends StatelessWidget {
  final String keyPrefix;
  final String title;
  final _AddressControllers controllers;
  final bool enabled;
  final bool sameAsRegistered;
  final bool residential;
  final ValueChanged<bool>? onSameAsRegisteredChanged;

  const _AddressSection({
    required this.keyPrefix,
    required this.title,
    required this.controllers,
    required this.enabled,
    this.sameAsRegistered = false,
    this.residential = false,
    this.onSameAsRegisteredChanged,
  });

  @override
  Widget build(BuildContext context) {
    // When "same as registered" is ticked the fields are disabled and the
    // registered address is submitted instead, so they are not validated.
    final validate = !sameAsRegistered;

    Widget field(
      String name,
      TextEditingController c,
      String label, {
      String? Function(String?)? validator,
      TextInputType? keyboard,
    }) => Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: TextFormField(
        key: Key('address-$keyPrefix-$name'),
        controller: c,
        enabled: enabled,
        keyboardType: keyboard,
        decoration: InputDecoration(
          labelText: label,
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
        ),
        validator: validate ? validator : null,
      ),
    );

    String? need(String label, String? v) =>
        (v == null || v.trim().isEmpty) ? 'Enter $label' : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 12),
        if (onSameAsRegisteredChanged != null)
          CheckboxListTile(
            key: Key('address-$keyPrefix-same'),
            contentPadding: EdgeInsets.zero,
            value: sameAsRegistered,
            onChanged: enabled || sameAsRegistered
                ? (v) => onSameAsRegisteredChanged!(v ?? false)
                : null,
            title: const Text('Same as Registered Address'),
            controlAffinity: ListTileControlAffinity.leading,
          ),
        field(
          'line1',
          controllers.line1,
          'Address Line 1',
          validator: (v) {
            final base = OwnerPaymentValidation.validateAddressLine(v);
            if (base != null || !residential) return base;
            return OwnerPaymentValidation.validateResidentialStreet(
              v ?? '',
              controllers.line2.text,
            );
          },
        ),
        field(
          'line2',
          controllers.line2,
          'Address Line 2',
          validator: (v) =>
              OwnerPaymentValidation.validateAddressLine(v, required: false),
        ),
        field(
          'city',
          controllers.city,
          'City',
          validator: (v) {
            final r = need('City', v);
            if (r != null) return r;
            if (residential && v!.trim().length > 32) {
              return 'Use at most 32 characters.';
            }
            return null;
          },
        ),
        field(
          'state',
          controllers.state,
          'State',
          validator: OwnerPaymentValidation.validateState,
        ),
        field(
          'pin',
          controllers.pinCode,
          'PIN Code',
          keyboard: TextInputType.number,
          validator: OwnerPaymentValidation.validatePinCode,
        ),
        field(
          'country',
          controllers.country,
          'Country',
          validator: (v) {
            final r = need('Country', v);
            if (r != null) return r;
            final c = v!.trim().toLowerCase();
            return (c == 'india' || c == 'in')
                ? null
                : 'Razorpay payouts support Indian addresses only.';
          },
        ),
      ],
    );
  }
}

/// Current Razorpay verification state shown above the form when editing.
class _ProviderStatusBanner extends StatelessWidget {
  final OwnerPaymentAccount account;

  const _ProviderStatusBanner({required this.account});

  @override
  Widget build(BuildContext context) {
    final onboarding = account.onboarding;
    final Color color;
    if (account.isVerified) {
      color = AppColors.success;
    } else if (account.needsAction || account.isFailed) {
      color = AppColors.error;
    } else {
      color = AppColors.warning;
    }
    return Container(
      key: const Key('payment-provider-status'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Razorpay verification: ${account.statusLabel}',
            style: TextStyle(
              color: color,
              fontWeight: FontWeight.w700,
              fontSize: 13,
            ),
          ),
          if ((onboarding.actionMessage ?? '').isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              onboarding.actionMessage!,
              style: const TextStyle(fontSize: 12),
            ),
          ],
          for (final r in onboarding.requirements) ...[
            const SizedBox(height: 4),
            Text('• ${r.message}', style: const TextStyle(fontSize: 12)),
          ],
        ],
      ),
    );
  }
}

void _fillAddress(_AddressControllers c, Map<String, String> values) {
  c.line1.text = values['line1'] ?? '';
  c.line2.text = values['line2'] ?? '';
  c.city.text = values['city'] ?? '';
  c.state.text = values['state'] ?? '';
  c.pinCode.text = values['pinCode'] ?? '';
  c.country.text = values['country'] ?? 'India';
}
