import 'package:easysave/widgets/cloud_photo_backup_icon.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('Cloud photo backup icon on light and dark surfaces', (
    tester,
  ) async {
    const sheet = Key('cloud-photo-backup-icon-sheet');
    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: RepaintBoundary(
            key: sheet,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _IconSample(surface: Color(0xFFFFF8FA), ink: Color(0xFF3D2933)),
                _IconSample(surface: Color(0xFF211A1E), ink: Color(0xFFF1DDE6)),
              ],
            ),
          ),
        ),
      ),
    );
    expect(
      tester.getSize(find.byType(CloudPhotoBackupIcon).first),
      const Size(24, 24),
    );
    await expectLater(
      find.byKey(sheet),
      matchesGoldenFile('goldens/cloud_photo_backup_icon.png'),
    );
  });
}

class _IconSample extends StatelessWidget {
  const _IconSample({required this.surface, required this.ink});

  final Color surface;
  final Color ink;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: surface,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: IconTheme(
          data: IconThemeData(color: ink, size: 24),
          child: const CloudPhotoBackupIcon(),
        ),
      ),
    );
  }
}
