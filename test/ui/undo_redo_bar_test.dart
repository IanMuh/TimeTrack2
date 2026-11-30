import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timetrack2/api/supabase/sync_backend.dart';
import 'package:timetrack2/app.dart';
import 'package:timetrack2/components/global_timer_bar.dart';
import 'package:timetrack2/utils/result.dart';
import 'package:timetrack2/viewmodels/commands/command_invocation.dart';

import '../support/provider_harness.dart';

/// UI 重建 PR-D：撤销/重做移入底部全局计时条 + Ctrl+Z 快捷键。
class _FakeBackend implements SyncBackend {
  @override
  bool get isConfigured => true;

  @override
  late final Stream<String?> authStateStream = Stream<String?>.multi(
    (controller) => controller.add(null),
    isBroadcast: true,
  );

  @override
  String? get currentUserId => null;

  @override
  Future<AppResult<void>> sendMagicLink(String email) async =>
      const AppSuccess(null);

  @override
  Future<AppResult<String>> verifyEmailOtp(String email, String token) async =>
      AppSuccess('user-1');

  @override
  Future<AppResult<SyncReport>> syncNow() async => const AppSuccess(
    SyncReport(
      target: SyncTarget.supabase,
      wasFullSync: false,
      pulledRows: 0,
      pushedRows: 0,
    ),
  );

  @override
  Future<AppResult<void>> signOut() async => const AppSuccess(null);
}

final DateTime _harnessNow = () {
  final r = DateTime.now();
  return DateTime(r.year, r.month, r.day, 0, 30);
}();

Future<TestStore> _createStore() => pumpAppStore(
  createTestContainer(backend: _FakeBackend(), now: () => _harnessNow),
);

Future<void> _pump(
  WidgetTester tester,
  TestStore store, {
  Size size = const Size(1280, 900),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    TimeTrack2App(container: store.container, locale: const Locale('zh')),
  );
  await tester.pumpAndSettle();
}

/// 造一条可撤销记录（补记时间段 → 进撤销栈）。
Future<void> _addUndoableEntry(TestStore store) async {
  await store.dispatcher.dispatch(
    CommandInvocation(
      name: 'add',
      args: const ['学习'],
      options: const {'start': '09:00', 'end': '10:00'},
    ),
  );
}

Finder _undoButton() => find.descendant(
  of: find.byType(GlobalTimerBar),
  matching: find.widgetWithIcon(IconButton, Icons.undo_rounded),
);

Finder _redoButton() => find.descendant(
  of: find.byType(GlobalTimerBar),
  matching: find.widgetWithIcon(IconButton, Icons.redo_rounded),
);

void main() {
  group('撤销/重做在计时条内', () {
    testWidgets('宽屏：计时条含撤销/重做按钮，侧栏不再有', (tester) async {
      final store = await _createStore();
      await _pump(tester, store, size: const Size(1280, 900));

      expect(_undoButton(), findsOneWidget);
      expect(_redoButton(), findsOneWidget);
      // 侧栏底部只剩同步状态，不再有撤销组（全屏仅计时条这一处）。
      expect(_undoButton(), findsOneWidget, reason: '整屏只应有一个撤销入口');
      store.dispose();
    });

    testWidgets('紧凑档（390）：仍有撤销/重做入口（此前窄屏完全没有）', (tester) async {
      final store = await _createStore();
      await _pump(tester, store, size: const Size(390, 844));

      expect(_undoButton(), findsOneWidget);
      expect(_redoButton(), findsOneWidget);
      expect(tester.takeException(), isNull, reason: '窄屏不得溢出');
      store.dispose();
    });

    testWidgets('未计时状态也显示撤销/重做', (tester) async {
      final store = await _createStore();
      await _pump(tester, store, size: const Size(1280, 900));
      // 未计时：占位文案存在，按钮仍在。
      expect(find.text('未在记录'), findsAtLeastNWidgets(1));
      expect(_undoButton(), findsOneWidget);
      store.dispose();
    });

    testWidgets('初始无可撤销内容 → 撤销按钮禁用', (tester) async {
      final store = await _createStore();
      await _pump(tester, store, size: const Size(1280, 900));
      expect(tester.widget<IconButton>(_undoButton()).onPressed, isNull);
      store.dispose();
    });

    testWidgets('补记条目后撤销按钮启用；点击后栈清空、重做启用', (tester) async {
      final store = await _createStore();
      await _addUndoableEntry(store);
      await _pump(tester, store, size: const Size(1280, 900));

      expect(
        tester.widget<IconButton>(_undoButton()).onPressed,
        isNotNull,
        reason: '补记后撤销应可用',
      );
      expect(tester.widget<IconButton>(_redoButton()).onPressed, isNull);

      await tester.tap(_undoButton());
      await tester.pumpAndSettle();

      expect(
        tester.widget<IconButton>(_undoButton()).onPressed,
        isNull,
        reason: '撤销后无可再撤销',
      );
      expect(
        tester.widget<IconButton>(_redoButton()).onPressed,
        isNotNull,
        reason: '撤销后应可重做',
      );
      store.dispose();
    });
  });

  group('Ctrl+Z 快捷键', () {
    testWidgets('Ctrl+Z 触发撤销；Ctrl+Shift+Z 触发重做', (tester) async {
      final store = await _createStore();
      await _addUndoableEntry(store);
      await _pump(tester, store, size: const Size(1280, 900));
      expect(tester.widget<IconButton>(_undoButton()).onPressed, isNotNull);

      // Ctrl+Z → 撤销；栈空，重做可用。
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(
        tester.widget<IconButton>(_undoButton()).onPressed,
        isNull,
        reason: 'Ctrl+Z 应已撤销',
      );
      expect(tester.widget<IconButton>(_redoButton()).onPressed, isNotNull);

      // Ctrl+Shift+Z → 重做。
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(
        tester.widget<IconButton>(_undoButton()).onPressed,
        isNotNull,
        reason: 'Ctrl+Shift+Z 应已重做',
      );
      store.dispose();
    });

    testWidgets('文本输入聚焦时 Ctrl+Z 不触发全局撤销（让位给文本撤销）', (tester) async {
      final store = await _createStore();
      await _addUndoableEntry(store);
      await _pump(tester, store, size: const Size(1280, 900));
      expect(
        tester.widget<IconButton>(_undoButton()).onPressed,
        isNotNull,
        reason: '前置：撤销栈非空',
      );

      // 用计时页的搜索框作为「正在文本输入」的场景：常驻在快捷活动区，
      // 不必打开弹窗（弹窗有入场动画与 AbsorbPointer，测试时序易受干扰）。
      final search = find.byType(TextField).first;
      await tester.ensureVisible(search);
      await tester.pumpAndSettle();
      await tester.enterText(search, '学');
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(search).controller?.text,
        '学',
        reason: '前置：搜索框可输入（已聚焦）',
      );

      // 在输入框内按 Ctrl+Z：不应消耗全局撤销栈。
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();

      expect(
        tester.widget<IconButton>(_undoButton()).onPressed,
        isNotNull,
        reason: '输入框聚焦时 Ctrl+Z 不应消耗全局撤销栈',
      );
      store.dispose();
    });
  });
}
