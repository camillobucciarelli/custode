import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// What covers the whole app while a vault is locked or backgrounded: above
/// the Navigator, so above every route, sheet, dialog, menu, snackbar and
/// tooltip, whenever it was opened. Everything beneath stays alive.
///
/// Wraps the [MaterialApp], whose `builder` must be [AppCover.builder].
class AppCover extends StatefulWidget {
  const AppCover({super.key, required this.child});

  final Widget child;

  static Widget builder(BuildContext context, Widget? child) =>
      _CoverLayer(child: child ?? const SizedBox.shrink());

  static AppCoverController of(BuildContext context) =>
      // Fails closed: without a host nothing could hide a locked vault.
      maybeOf(context) ?? (throw StateError('No AppCover above this context.'));

  static AppCoverController? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<_CoverScope>()?.controller;

  /// Awaits [ask], an OS prompt or picker, which sits above the cover. Null
  /// when the app was locked meanwhile, even if it is unlocked again by now:
  /// what an unlocked app asked for is neither shown nor written after a
  /// lock. [notice] says so, for an answer the user did give.
  static Future<T?> unlessLocked<T>(
    BuildContext context,
    Future<T> ask, {
    String? notice,
  }) async {
    final cover = maybeOf(context);
    if (cover == null) return ask;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final startedLocked = cover.blocks;
    final locks = cover._locks;
    final answer = await ask;
    // Asked first: it raises a lock that is due but has not ticked yet.
    final due = cover.lockCheck?.call() ?? false;
    if (!due && !startedLocked && locks == cover._locks) return answer;
    if (notice != null && answer != null) {
      // Stays: it may be raised behind the lock.
      messenger?.showSnackBar(
        SnackBar(
          content: Text(notice),
          showCloseIcon: true,
          duration: const Duration(minutes: 5),
        ),
      );
    }
    return null;
  }

  @override
  State<AppCover> createState() => _AppCoverState();
}

class AppCoverController extends ChangeNotifier {
  Object? _owner;
  Widget? _cover;
  bool _blocks = false;
  int _locks = 0;
  final _navigator = GlobalKey<NavigatorState>();

  /// True while the app beneath takes no input at all.
  bool get blocks => _blocks;

  /// Whether the vault must not give an answer now, locking it first if that
  /// is due. Set by whoever can lock.
  bool Function()? lockCheck;

  /// A lock happened. A blocking [show] counts by itself; leaving the vault
  /// raises no cover, so it says so here.
  void noteLock() => _locks++;

  /// How many locks there have been.
  int get locks => _locks;

  /// Puts [cover] over the app. With [blocks], nothing beneath can be touched,
  /// typed into, read by assistive technology or popped.
  void show(Object owner, Widget cover, {required bool blocks}) {
    if (blocks && !_blocks) noteLock();
    _owner = owner;
    _cover = cover;
    _blocks = blocks;
    notifyListeners();
  }

  /// A no-op unless [owner] put up what is showing.
  void clear(Object owner) {
    if (!identical(_owner, owner)) return;
    _owner = _cover = null;
    _blocks = false;
    notifyListeners();
  }
}

class _CoverScope extends InheritedWidget {
  const _CoverScope({required this.controller, required super.child});

  final AppCoverController controller;

  @override
  bool updateShouldNotify(_CoverScope old) => false;
}

/// Above the [MaterialApp] so that it hears system back before the app's
/// Navigator does: observers are asked in the order they were added.
class _AppCoverState extends State<AppCover> with WidgetsBindingObserver {
  final _controller = AppCoverController();

  /// Each pointer that is down: where it started, and where it is now.
  final Map<int, (PointerEvent, PointerEvent)> _pointers = {};
  bool _blocked = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    GestureBinding.instance.pointerRouter.addGlobalRoute(_trackPointer);
    _controller.addListener(_onChanged);
  }

  @override
  void dispose() {
    _controller.removeListener(_onChanged);
    GestureBinding.instance.pointerRouter.removeGlobalRoute(_trackPointer);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _trackPointer(PointerEvent event) {
    if (event is PointerDownEvent || event is PointerPanZoomStartEvent) {
      _pointers[event.pointer] = (event, event);
    } else if (event is PointerUpEvent ||
        event is PointerCancelEvent ||
        event is PointerPanZoomEndEvent) {
      _pointers.remove(event.pointer);
    } else if (_pointers[event.pointer] case (final start, _)) {
      _pointers[event.pointer] = (start, event);
    }
  }

  /// A drag that was recognised ends, not cancels, when its pointer does, and
  /// ending can dismiss a sheet or pop a page. So first take the pointer back
  /// to where it started, late enough that it has no velocity left.
  void _abortPointer(PointerEvent start, PointerEvent last) {
    final later = last.timeStamp + const Duration(seconds: 1);
    GestureBinding.instance
      ..handlePointerEvent(
        last is PointerPanZoomUpdateEvent
            // Not copyWith: on this event it drops the pointer id.
            ? PointerPanZoomUpdateEvent(
                viewId: last.viewId,
                pointer: last.pointer,
                device: last.device,
                position: last.position,
                timeStamp: later,
                panDelta: -last.pan,
              )
            : PointerMoveEvent(
                viewId: last.viewId,
                pointer: last.pointer,
                device: last.device,
                kind: last.kind,
                buttons: last.buttons,
                timeStamp: later,
                position: start.position,
                delta: start.position - last.position,
              ),
      )
      ..cancelPointer(last.pointer);
  }

  /// What the user started before the lock must not finish behind it.
  void _onChanged() {
    final blocks = _controller.blocks;
    if (blocks && !_blocked) {
      for (final (start, last) in _pointers.values.toList()) {
        _abortPointer(start, last);
      }
      _endBackGesture();
    }
    _blocked = blocks;
  }

  /// A predictive back already under way has its route listening, and a commit
  /// would pop it. Cancel it, then start a "button" back: no route takes one,
  /// so the binding forgets who was listening.
  void _endBackGesture() {
    for (final call in const [
      MethodCall('cancelBackGesture'),
      MethodCall('startBackGesture', {
        'touchOffset': null,
        'progress': 0.0,
        'swipeEdge': 0,
      }),
    ]) {
      ServicesBinding.instance.channelBuffers.push(
        SystemChannels.backGesture.name,
        const StandardMethodCodec().encodeMethodCall(call),
        (_) {},
      );
    }
  }

  @override
  Future<bool> didPopRoute() async {
    if (!_controller.blocks) return false;
    // Back reaches what the cover itself opened, and otherwise leaves the app.
    final popped =
        await _controller._navigator.currentState?.maybePop() ?? false;
    if (!popped) unawaited(SystemNavigator.pop());
    return true;
  }

  @override
  Widget build(BuildContext context) =>
      _CoverScope(controller: _controller, child: widget.child);
}

class _CoverLayer extends StatefulWidget {
  const _CoverLayer({required this.child});

  final Widget child;

  @override
  State<_CoverLayer> createState() => _CoverLayerState();
}

class _CoverLayerState extends State<_CoverLayer> {
  late final AppCoverController _controller = AppCover.of(context);
  bool _blocked = false;
  FocusNode? _focused;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onChanged);
  }

  @override
  void dispose() {
    _controller.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    final blocks = _controller.blocks;
    if (blocks && !_blocked) {
      _focused = FocusManager.instance.primaryFocus;
      unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide'));
    } else if (!blocks && _blocked) {
      final focused = _focused;
      _focused = null;
      // Once the app beneath can take focus again.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (focused?.context?.mounted ?? false) focused!.requestFocus();
      });
    }
    _blocked = blocks;
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final cover = _controller._cover;
    final blocks = _controller.blocks;
    return Stack(
      fit: StackFit.expand,
      children: [
        // The same wrappers covered or not, so nothing beneath is rebuilt.
        IgnorePointer(
          ignoring: blocks,
          child: ExcludeSemantics(
            excluding: blocks,
            child: ExcludeFocus(excluding: blocks, child: widget.child),
          ),
        ),
        if (cover != null && !blocks) cover,
        // Its own Navigator, so that what the cover asks is asked above it.
        if (cover != null && blocks)
          HeroControllerScope.none(
            child: Navigator(
              key: _controller._navigator,
              onGenerateRoute: (_) => PageRouteBuilder<void>(
                transitionDuration: Duration.zero,
                pageBuilder: (_, _, _) => ListenableBuilder(
                  listenable: _controller,
                  builder: (_, _) =>
                      _controller._cover ?? const SizedBox.shrink(),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// [PredictiveBackPageTransitionsBuilder], switched off for covered routes.
///
/// A predictive back reaches every route that accepts it: a binding observer
/// cannot claim it for the cover. A route that refuses to be popped is the only
/// one that does not accept.
class CoverAwarePageTransitionsBuilder extends PageTransitionsBuilder {
  const CoverAwarePageTransitionsBuilder();

  static const _predictive = PredictiveBackPageTransitionsBuilder();

  @override
  Duration get transitionDuration => _predictive.transitionDuration;

  @override
  Duration get reverseTransitionDuration =>
      _predictive.reverseTransitionDuration;

  @override
  DelegatedTransitionBuilder? get delegatedTransition =>
      _predictive.delegatedTransition;

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final cover = AppCover.maybeOf(context);
    return _predictive.buildTransitions(
      route,
      context,
      animation,
      secondaryAnimation,
      cover == null
          ? child
          : ListenableBuilder(
              listenable: cover,
              child: child,
              builder: (_, child) =>
                  PopScope<Object?>(canPop: !cover.blocks, child: child!),
            ),
    );
  }
}
