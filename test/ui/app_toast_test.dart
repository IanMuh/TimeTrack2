import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timetrack2/components/app_toast.dart';
import 'package:timetrack2/constants/layout.dart';
import 'package:timetrack2/components/feedback.dart';
import 'package:timetrack2/l10n/app_localizations.dart';
import 'package:timetrack2/viewmodels/commands/command_invocation.dart';

/// 轻提示（Toast）：位置在左下、短时、半透明、单条顶替、销毁即清理。
///
/// 取代 Material SnackBar 的动因是 SnackBar 只能贴底居中，会压住底部全局
/// 计时条（用户反馈「阻挡了原本位置的信息」）。
Widget _host({Size size = const Size(1280, 900)}) {
  return MaterialApp(
    locale: const Locale('zh'),
    localizationsDelegates: const [
      AppLocalizations.delegate,
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    supportedLocales: AppLocalizations.supportedLocales,
    home: const Scaffold(body: SizedBox.expand()),
  );
}

Future<void> _pumpHost(WidgetTester tester, {Size size = const Size(1280, 900)}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(_host(size: size));
  await tester.pump();
}

void main() {
  tearDown(AppToast.dismiss);

  group('位置与外观', () {
    testWidgets('宽屏：出现在左下角、计时条上方（不压住计时条）', (tester) async {
      await _pumpHost(tester);
      final context = tester.element(find.byType(Scaffold));
      AppToast.show(context, message: '已切换到活动');
      await tester.pumpAndSettle();

      final rect = tester.getRect(find.text('已切换到活动'));
      // 左侧：距屏幕左边缘 ≈ toastLeftInset（不是居中）。
      expect(rect.left, lessThan(200), reason: '应贴左，而不是像 SnackBar 居中');
      // 底部：在计时条（60）+ 间距之上，避免遮挡常驻信息。
      final screenH = tester.view.physicalSize.height;
      final distanceFromBottom = screenH - rect.bottom;
      expect(
        distanceFromBottom,
        greaterThanOrEqualTo(AppLayout.timerBarHeight),
        reason: '不得落在计时条区域内',
      );
    });

    testWidgets('紧凑档：再让开底部导航高度', (tester) async {
      await _pumpHost(tester, size: const Size(390, 844));
      final context = tester.element(find.byType(Scaffold));
      AppToast.show(context, message: '已停止');
      await tester.pumpAndSettle();

      final rect = tester.getRect(find.text('已停止'));
      final distanceFromBottom = 844 - rect.bottom;
      expect(
        distanceFromBottom,
        greaterThanOrEqualTo(
          AppLayout.timerBarHeight + AppLayout.bottomNavHeight,
        ),
        reason: '紧凑档需让开计时条 + 底部导航',
      );
    });

    testWidgets('底色半透明（不是 SnackBar 式实底）', (tester) async {
      await _pumpHost(tester);
      final context = tester.element(find.byType(Scaffold));
      AppToast.show(context, message: '已完成');
      await tester.pumpAndSettle();

      // 找到承载底色的 Container（Toast 卡片本体）。
      final container = tester.widget<Container>(
        find
            .ancestor(
              of: find.text('已完成'),
              matching: find.byType(Container),
            )
            .first,
      );
      final decoration = container.decoration! as BoxDecoration;
      expect(
        decoration.color!.a,
        closeTo(AppToastSpec.backgroundAlpha, 0.02),
        reason: '底色应带明显透明度',
      );
      expect(decoration.color!.a, lessThan(1.0));
    });
  });

  group('时长', () {
    testWidgets('纯成功提示 2s 后自动消失（原 SnackBar 默认 4s）', (tester) async {
      await _pumpHost(tester);
      final context = tester.element(find.byType(Scaffold));
      AppToast.show(context, message: '已切换');
      await tester.pump();
      expect(find.text('已切换'), findsOneWidget);
      expect(AppToastSpec.shortDuration, const Duration(milliseconds: 2000));

      await tester.pump(AppToastSpec.shortDuration);
      await tester.pumpAndSettle();
      expect(find.text('已切换'), findsNothing);
    });

    testWidgets('带动作时延长为 longDuration', (tester) async {
      await _pumpHost(tester);
      final context = tester.element(find.byType(Scaffold));
      var acted = false;
      AppToast.show(
        context,
        message: '已删除',
        action: '撤销',
        onAction: () => acted = true,
      );
      await tester.pumpAndSettle();

      // shortDuration 过后仍在（因为带动作走 longDuration）。
      await tester.pump(AppToastSpec.shortDuration);
      expect(find.text('已删除'), findsOneWidget);

      await tester.tap(find.text('撤销'));
      await tester.pumpAndSettle();
      expect(acted, isTrue);
      expect(find.text('已删除'), findsNothing, reason: '动作即消费，点完收起');
    });

    testWidgets('动作内再弹新提示：新提示不被旧动作的收起误删', (tester) async {
      await _pumpHost(tester);
      final context = tester.element(find.byType(Scaffold));
      AppToast.show(
        context,
        message: '已删除',
        action: '撤销',
        // 点「撤销」后立刻弹一条新提示——旧实现的无参数全局 dismiss()
        // 会把这条新提示一并移除（新提示瞬消）。
        onAction: () => AppToast.show(context, message: '已撤销'),
      );
      await tester.pumpAndSettle();
      expect(find.text('已删除'), findsOneWidget);

      await tester.tap(find.text('撤销'));
      await tester.pumpAndSettle();

      expect(find.text('已删除'), findsNothing, reason: '旧提示收起');
      expect(find.text('已撤销'), findsOneWidget,
          reason: 'onAction 内新弹的提示必须存活');
    });

    testWidgets('错误提示加图标且用 longDuration', (tester) async {
      await _pumpHost(tester);
      final context = tester.element(find.byType(Scaffold));
      AppToast.show(context, message: '操作失败', isError: true);
      await tester.pumpAndSettle();

      expect(find.byIcon(Icons.error_outline), findsOneWidget);
      await tester.pump(AppToastSpec.shortDuration);
      expect(find.text('操作失败'), findsOneWidget, reason: '错误提示停留更久');
    });
  });

  group('指令结果文案', () {
    testWidgets('切换成功显示具体活动名（不是通用「已切换到活动」）', (tester) async {
      await _pumpHost(tester);
      final context = tester.element(find.byType(Scaffold));
      showCommandResultToast(
        context,
        const CommandSuccess<String>(
          data: '学习',
          message: CommandMessages.switchedToActivity,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('已切换到「学习」'), findsOneWidget);
      expect(find.text('已切换到活动'), findsNothing);
    });

    testWidgets('停止成功显示具体活动名', (tester) async {
      await _pumpHost(tester);
      final context = tester.element(find.byType(Scaffold));
      showCommandResultToast(
        context,
        const CommandSuccess<String>(
          data: '通勤',
          message: CommandMessages.stoppedActivity,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('已停止「通勤」'), findsOneWidget);
    });

    testWidgets('data 缺失时回退到通用描述（不出现空引号）', (tester) async {
      await _pumpHost(tester);
      final context = tester.element(find.byType(Scaffold));
      showCommandResultToast(
        context,
        const CommandSuccess<String>(
          message: CommandMessages.stoppedActivity,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('已停止当前活动'), findsOneWidget);
      expect(find.textContaining('cmd:'), findsNothing, reason: '不得露出内部语义标识');
    });

    testWidgets('失败结果用错误态呈现', (tester) async {
      await _pumpHost(tester);
      final context = tester.element(find.byType(Scaffold));
      showCommandResultToast(
        context,
        const CommandFailure('活动不存在：不存在'),
      );
      await tester.pumpAndSettle();
      expect(find.text('活动不存在：不存在'), findsOneWidget);
      expect(find.byIcon(Icons.error_outline), findsOneWidget);
    });
  });

  group('与模态弹窗协作', () {
    testWidgets('弹窗关闭后弹出的提示可见（不被残留路由遮挡）', (tester) async {
      await _pumpHost(tester);
      final pageContext = tester.element(find.byType(Scaffold));

      // 打开一个模态弹窗。
      showDialog<void>(
        context: pageContext,
        builder: (dialogContext) => AlertDialog(
          content: const Text('选择器'),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.of(dialogContext).pop();
                // 与真实「选完事项」同序：先关弹窗，再弹提示。
                AppToast.show(pageContext, message: '已切换到活动');
              },
              child: const Text('确定'),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('选择器'), findsOneWidget);

      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();

      expect(find.text('选择器'), findsNothing, reason: '弹窗应已关闭');
      expect(
        find.text('已切换到活动'),
        findsOneWidget,
        reason: '提示应在弹窗关闭后可见',
      );
    });
  });

  group('单条策略与生命周期', () {
    testWidgets('新提示顶替旧提示（不叠两条）', (tester) async {
      await _pumpHost(tester);
      final context = tester.element(find.byType(Scaffold));
      AppToast.show(context, message: '第一条');
      await tester.pumpAndSettle();
      expect(find.text('第一条'), findsOneWidget);

      AppToast.show(context, message: '第二条');
      await tester.pumpAndSettle();
      expect(find.text('第一条'), findsNothing);
      expect(find.text('第二条'), findsOneWidget);
    });

    testWidgets('手动关闭键可用', (tester) async {
      await _pumpHost(tester);
      final context = tester.element(find.byType(Scaffold));
      AppToast.show(
        context,
        message: '已切换',
        action: '撤销',
        onAction: () {},
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();
      expect(find.text('已切换'), findsNothing);
    });

    testWidgets('控件树销毁后不留 pending timer', (tester) async {
      await _pumpHost(tester);
      final context = tester.element(find.byType(Scaffold));
      AppToast.show(context, message: '已切换');
      await tester.pump();

      // 换掉整棵树：Toast 宿主 dispose 时应取消停留计时，否则测试框架会在
      // 收尾校验时报 "A Timer is still pending"（本用例通过即证明已取消）。
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      // 静态引用可能仍指向已被移除的条目（真实使用中下一次 show 会先
      // dismiss 它），关键是悬空 timer 已不存在。
      AppToast.dismiss();
      expect(AppToast.isVisible, isFalse);
    });

    testWidgets('无 Overlay 环境（纯组件）静默跳过不抛错', (tester) async {
      // 没有 MaterialApp/Overlay 的裸 widget 树。
      await tester.pumpWidget(const SizedBox());
      final context = tester.element(find.byType(SizedBox));
      expect(
        () => AppToast.show(context, message: '无宿主'),
        returnsNormally,
      );
    });
  });
}
