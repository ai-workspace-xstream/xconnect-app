import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xconnect/utils/app_theme.dart';
import 'package:xconnect/widgets/glass_surface.dart';

void main() {
  for (final dark in [true, false]) {
    testWidgets(
        'compact dock keeps accessible targets and bottom inset, dark=$dark',
        (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      int selected = 0;
      await tester.pumpWidget(MaterialApp(
          theme: dark ? AppTheme.darkTheme : AppTheme.mobileLight,
          home: MediaQuery(
              data: const MediaQueryData(
                  padding: EdgeInsets.only(bottom: 34), highContrast: false),
              child: StatefulBuilder(
                  builder: (context, update) => Scaffold(
                          bottomNavigationBar: GlassDock(
                              index: selected,
                              onSelect: (i) => update(() => selected = i),
                              items: const [
                            (label: 'Home', icon: Icon(Icons.home_outlined)),
                            (
                              label: 'Account',
                              icon: Icon(Icons.extension_outlined)
                            ),
                            (
                              label: 'Settings',
                              icon: Icon(Icons.settings_outlined)
                            )
                          ]))))));
      await tester.pumpAndSettle();
      for (final (i, label) in ['Home', 'Account', 'Settings'].indexed) {
        final target = find.bySemanticsLabel(label);
        expect(tester.getSize(target).shortestSide, greaterThanOrEqualTo(48));
        expect(tester.getBottomLeft(target).dy, lessThanOrEqualTo(606));
        await tester.tap(target);
        await tester.pumpAndSettle();
        expect(selected, i);
        expect(tester.takeException(), isNull);
      }
    });
  }
}
