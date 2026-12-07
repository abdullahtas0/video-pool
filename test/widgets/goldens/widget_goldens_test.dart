import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:video_pool/video_pool.dart';

Widget _frame(Widget child) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(useMaterial3: true),
  home: Center(
    child: RepaintBoundary(
      child: SizedBox(width: 240, height: 320, child: child),
    ),
  ),
);

void main() {
  testWidgets('overlay paused', (tester) async {
    await tester.pumpWidget(
      _frame(
        const ColoredBox(
          color: Color(0xFF203040),
          child: VideoOverlay(lifecycleState: LifecycleState.paused),
        ),
      ),
    );
    await expectLater(
      find.byType(RepaintBoundary).first,
      matchesGoldenFile('overlay_paused.png'),
    );
  });

  testWidgets('overlay buffering', (tester) async {
    await tester.pumpWidget(
      _frame(
        const ColoredBox(
          color: Color(0xFF203040),
          child: VideoOverlay(lifecycleState: LifecycleState.buffering),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    await expectLater(
      find.byType(RepaintBoundary).first,
      matchesGoldenFile('overlay_buffering.png'),
    );
  });

  testWidgets('error with retry', (tester) async {
    await tester.pumpWidget(
      _frame(VideoErrorWidget(errorMessage: 'Network error', onRetry: () {})),
    );
    await expectLater(
      find.byType(RepaintBoundary).first,
      matchesGoldenFile('error_retry.png'),
    );
  });

  testWidgets('thumbnail placeholder', (tester) async {
    await tester.pumpWidget(
      _frame(
        const VideoThumbnail(
          placeholder: ColoredBox(
            color: Color(0xFF445566),
            child: Center(child: Icon(Icons.movie, size: 48)),
          ),
        ),
      ),
    );
    await expectLater(
      find.byType(RepaintBoundary).first,
      matchesGoldenFile('thumbnail_placeholder.png'),
    );
  });
}
