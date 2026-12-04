// Location: lib/screens/avatar_picker_sheet.dart
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../services/builtin_avatar.dart';
import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';

/// Built-in avatar picker (v1.9.3): the 12 illustrations in a
/// 3-column grid like the screenshot the user sent, with a Save
/// button. Returns the chosen asset path, or null on dismiss.
/// [currentAsset] pre-selects the illustration the chat already
/// shows (a set photo has no asset — then nothing is pre-selected).
Future<String?> showBuiltinAvatarPicker(
  BuildContext context, {
  String? currentAsset,
}) {
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (ctx) => _BuiltinAvatarPickerSheet(currentAsset: currentAsset),
  );
}

class _BuiltinAvatarPickerSheet extends StatefulWidget {
  const _BuiltinAvatarPickerSheet({this.currentAsset});
  final String? currentAsset;

  @override
  State<_BuiltinAvatarPickerSheet> createState() =>
      _BuiltinAvatarPickerSheetState();
}

class _BuiltinAvatarPickerSheetState extends State<_BuiltinAvatarPickerSheet> {
  String? _selected;

  @override
  void initState() {
    super.initState();
    _selected = widget.currentAsset;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: scheme.outlineVariant,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 20),
            Text(
              'Choose an avatar',
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w700,
                color: scheme.onSurface,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              'Built-in illustrations — pick one, no photo needed.',
              style: TextStyle(fontSize: 14, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 16),
            GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                mainAxisSpacing: Responsive.hPct(context, 0.02),
                crossAxisSpacing: Responsive.wPct(context, 0.04),
              ),
              itemCount: kBuiltinAvatarAssets.length,
              itemBuilder: (ctx, i) {
                final asset = kBuiltinAvatarAssets[i];
                final selected = _selected == asset;
                return GestureDetector(
                  onTap: () => setState(() => _selected = asset),
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Container(
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: selected
                              ? Border.all(color: scheme.primary, width: 3)
                              : null,
                        ),
                        child: ClipOval(
                          child: SvgPicture.asset(asset, fit: BoxFit.cover),
                        ),
                      ),
                      if (selected)
                        Positioned(
                          right: 0,
                          bottom: 0,
                          child: Container(
                            width: 22,
                            height: 22,
                            decoration: BoxDecoration(
                              color: scheme.primary,
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: scheme.surface,
                                width: 2,
                              ),
                            ),
                            child: Icon(
                              Icons.check_rounded,
                              size: 14,
                              color: scheme.onPrimary,
                            ),
                          ),
                        ),
                    ],
                  ),
                );
              },
            ),
            const SizedBox(height: 20),
            // Full-width primary Save: the bottom-right pill was
            // far too small. Same look, same height/radius — just
            // the full sheet width, like the app's other sheet
            // actions (BuraqPillButton fullWidth).
            BuraqPillButton(
              label: 'Save',
              fullWidth: true,
              onPressed: _selected == null
                  ? null
                  : () => Navigator.pop(context, _selected),
            ),
          ],
        ),
      ),
    );
  }
}
