import 'dart:async';
import 'dart:math' as math;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:holyverso/core/errors/app_error_mapper.dart';
import 'package:holyverso/core/l10n/app_localizations.dart';
import 'package:holyverso/core/services/app_runtime_storage.dart';
import 'package:holyverso/core/theme/app_colors.dart';
import 'package:holyverso/core/theme/app_design_tokens.dart';
import 'package:holyverso/core/theme/app_text_styles.dart';
import 'package:holyverso/data/creator_profiles/creator_profiles_repository.dart';
import 'package:holyverso/data/devotionals/devotionals_repository.dart';
import 'package:holyverso/domain/creator_profiles/creator_profile.dart';
import 'package:holyverso/domain/devotionals/devotional.dart';
import 'package:holyverso/domain/devotionals/devotional_comment.dart';
import 'package:holyverso/domain/devotionals/devotional_feed_mode.dart';
import 'package:holyverso/domain/devotionals/devotional_verse_reference.dart';
import 'package:holyverso/presentation/screens/devotionals/devotional_feed_reader_args.dart';
import 'package:holyverso/presentation/state/auth/auth_controller.dart';
import 'package:holyverso/presentation/state/devotionals/devotional_comments_controller.dart';
import 'package:holyverso/presentation/state/devotionals/devotional_comments_state.dart';
import 'package:holyverso/presentation/state/devotionals/devotional_feed_reader_controller.dart';
import 'package:holyverso/presentation/state/devotionals/devotional_feed_reader_state.dart';
import 'package:holyverso/presentation/state/devotionals/devotional_listening_controller.dart';
import 'package:holyverso/presentation/state/devotionals/devotional_listening_state.dart';
import 'package:holyverso/presentation/state/devotionals/devotionals_feed_controller.dart';
import 'package:holyverso/presentation/widgets/devotionals/devotional_content_view.dart';
import 'package:holyverso/presentation/widgets/devotionals/devotional_feed_context_copy.dart';
import 'package:holyverso/presentation/widgets/devotionals/devotional_reading_scale_gesture.dart';
import 'package:holyverso/presentation/widgets/devotionals/devotional_reference_preview.dart';
import 'package:share_plus/share_plus.dart';

const SystemUiOverlayStyle _readerOverlayStyle = SystemUiOverlayStyle(
  statusBarColor: Colors.transparent,
  statusBarIconBrightness: Brightness.light,
  statusBarBrightness: Brightness.dark,
  systemNavigationBarColor: AppColors.midnightFaith,
  systemNavigationBarIconBrightness: Brightness.light,
);
const double _readerPageSettleThreshold = 0.18;
const double _readerPageSettleVelocity = 700;

enum _ReaderMenuAction { report }

enum _ReaderEdgeDirection { previous, next }

class PublicDevotionalFeedReaderScreen extends ConsumerStatefulWidget {
  const PublicDevotionalFeedReaderScreen({
    super.key,
    required this.devotionalId,
    required this.readerArgs,
  });

  final String devotionalId;
  final DevotionalFeedReaderArgs readerArgs;

  @override
  ConsumerState<PublicDevotionalFeedReaderScreen> createState() =>
      _PublicDevotionalFeedReaderScreenState();
}

class _PublicDevotionalFeedReaderScreenState
    extends ConsumerState<PublicDevotionalFeedReaderScreen>
    with WidgetsBindingObserver {
  late final PageController _pageController;
  late final DevotionalListeningController _listeningController;
  final TextEditingController _commentController = TextEditingController();
  final Map<String, ScrollController> _scrollControllers =
      <String, ScrollController>{};
  _ReaderEdgeDirection? _edgeDirection;
  int? _edgeTargetIndex;
  double _edgeDragOffset = 0;
  bool _isSettlingPage = false;
  bool _isResolvingEdgeTarget = false;
  bool _isTogglingFollow = false;
  bool _isHandlingListeningCompletion = false;
  int _edgeResolveToken = 0;
  String? _pendingAutoPlayDevotionalId;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _listeningController = ref.read(
      devotionalListeningControllerProvider.notifier,
    );
    _pageController = PageController();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _configureReader();
    });
  }

  @override
  void didUpdateWidget(covariant PublicDevotionalFeedReaderScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.devotionalId != widget.devotionalId ||
        oldWidget.readerArgs != widget.readerArgs) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _configureReader();
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_listeningController.stop());
    _pageController.dispose();
    _commentController.dispose();
    for (final controller in _scrollControllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  double get _viewportDimension {
    if (_pageController.hasClients) {
      return _pageController.position.viewportDimension;
    }
    return MediaQuery.sizeOf(context).height;
  }

  Future<void> _configureReader() async {
    final deviceId = await ref
        .read(appRuntimeStorageProvider)
        .getOrCreateDeviceId();
    if (!mounted) {
      return;
    }

    await ref
        .read(devotionalFeedReaderControllerProvider.notifier)
        .configure(
          readerArgs: widget.readerArgs,
          devotionalId: widget.devotionalId,
          deliveryToken: widget.readerArgs.initialDeliveryToken,
          deviceId: deviceId,
        );

    if (!mounted) {
      return;
    }

    final readerState = ref.read(devotionalFeedReaderControllerProvider);
    if (_pageController.hasClients &&
        readerState.activeIndex != _pageController.page?.round()) {
      _pageController.jumpToPage(readerState.activeIndex);
    }
    _clearEdgeTransition();
    await ref
        .read(devotionalCommentsControllerProvider.notifier)
        .load(widget.devotionalId);
    unawaited(
      ref.read(devotionalListeningControllerProvider.notifier).primeConfig(),
    );
  }

  ScrollController _scrollControllerFor(String devotionalId) {
    return _scrollControllers.putIfAbsent(devotionalId, ScrollController.new);
  }

  Future<void> _share(Devotional devotional) async {
    final feedSnapshot = ref
        .read(devotionalFeedReaderControllerProvider.notifier)
        .feedSnapshotFor(devotional.id);
    final result = await ref
        .read(devotionalsRepositoryProvider)
        .shareDevotional(
          devotional.id,
          deliveryToken:
              feedSnapshot?.deliveryToken ??
              (widget.readerArgs.initialDevotionalId == devotional.id
                  ? widget.readerArgs.initialDeliveryToken
                  : null),
        );

    if (!mounted) {
      return;
    }

    final shareText = [
      devotional.title.trim(),
      if (devotional.previewText.isNotEmpty) devotional.previewText,
      result.shareUrl,
    ].join('\n\n');

    final box = context.findRenderObject() as RenderBox?;
    final origin = box != null
        ? (box.localToGlobal(Offset.zero) & box.size)
        : const Rect.fromLTWH(0, 0, 1, 1);

    await Share.share(
      shareText,
      subject: context.l10n.shareDevotional,
      sharePositionOrigin: origin,
    );

    if (!mounted) {
      return;
    }

    await ref
        .read(devotionalFeedReaderControllerProvider.notifier)
        .registerShare(shareCount: result.shareCount);
  }

  Future<void> _submitComment() async {
    final content = _commentController.text.trim();
    if (content.isEmpty) {
      return;
    }

    final before = ref.read(devotionalCommentsControllerProvider).total;
    await ref
        .read(devotionalCommentsControllerProvider.notifier)
        .addComment(content);
    _commentController.clear();

    final after = ref.read(devotionalCommentsControllerProvider).total;
    if (after != before) {
      ref
          .read(devotionalFeedReaderControllerProvider.notifier)
          .syncCommentCount(after);
    }
  }

  Future<void> _openComments() async {
    final devotionalId = ref
        .read(devotionalFeedReaderControllerProvider)
        .activeDevotionalId;
    if (devotionalId == null) {
      return;
    }

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => _CommentsBottomSheet(
        commentController: _commentController,
        onSubmitComment: _submitComment,
      ),
    );
  }

  Future<void> _openAuthor(Devotional devotional) async {
    await context.push('/users/${devotional.author.id}');
  }

  Future<void> _openReferencePreview(DevotionalVerseReference reference) {
    return showDevotionalReferencePreview(context, reference: reference);
  }

  void _syncCreatorProfile(
    CreatorProfile profile, {
    required bool syncFollowingFeed,
  }) {
    ref
        .read(devotionalFeedReaderControllerProvider.notifier)
        .syncCreatorProfile(
          creatorId: profile.id,
          following: profile.followedByMe,
          handle: profile.handle,
          avatarUrl: profile.avatarUrl,
          syncFeed: false,
        );
    ref
        .read(forYouFeedControllerProvider.notifier)
        .syncCreatorProfile(
          creatorId: profile.id,
          following: profile.followedByMe,
          handle: profile.handle,
          avatarUrl: profile.avatarUrl,
        );
    if (!syncFollowingFeed) {
      return;
    }
    ref
        .read(followingFeedControllerProvider.notifier)
        .syncCreatorProfile(
          creatorId: profile.id,
          following: profile.followedByMe,
          handle: profile.handle,
          avatarUrl: profile.avatarUrl,
        );
  }

  Future<void> _toggleFollow(Devotional devotional) async {
    if (_isTogglingFollow || devotional.author.id.isEmpty) {
      return;
    }

    final authState = ref.read(authControllerProvider);
    if (!authState.isAuthenticated) {
      final message = Uri.encodeComponent(context.l10n.loginRequiredMessage);
      context.go('/login?message=$message');
      return;
    }

    if (authState.user?.id == devotional.author.id) {
      return;
    }

    setState(() {
      _isTogglingFollow = true;
    });

    try {
      final repository = ref.read(creatorProfilesRepositoryProvider);
      final updated = devotional.author.following
          ? await repository.unfollowCreator(devotional.author.id)
          : await repository.followCreator(devotional.author.id);

      if (!mounted) {
        return;
      }

      final shouldSyncFollowingFeed =
          widget.readerArgs.feedMode != DevotionalFeedMode.following ||
          updated.followedByMe;
      _syncCreatorProfile(updated, syncFollowingFeed: shouldSyncFollowingFeed);
      if (shouldSyncFollowingFeed) {
        await ref.read(followingFeedControllerProvider.notifier).refresh();
      }
    } catch (error) {
      if (!mounted) {
        return;
      }
      final message = AppErrorMapper.toMessage(
        error,
        l10n: context.l10n,
        fallbackMessage: context.l10n.creatorProfileFollowError,
      );
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    } finally {
      if (mounted) {
        setState(() {
          _isTogglingFollow = false;
        });
      }
    }
  }

  Future<void> _handlePageChanged(int index) async {
    _clearEdgeTransition();
    await ref
        .read(devotionalFeedReaderControllerProvider.notifier)
        .activateIndex(index);
    final activeDevotionalId = ref
        .read(devotionalFeedReaderControllerProvider)
        .activeDevotionalId;
    if (activeDevotionalId == null || !mounted) {
      return;
    }
    _commentController.clear();
    await ref
        .read(devotionalCommentsControllerProvider.notifier)
        .load(activeDevotionalId);
    if (_pendingAutoPlayDevotionalId == activeDevotionalId) {
      final keepPlayerVisible = ref
          .read(devotionalListeningControllerProvider)
          .isPlayerVisible;
      _pendingAutoPlayDevotionalId = null;
      await ref
          .read(devotionalListeningControllerProvider.notifier)
          .playDevotional(activeDevotionalId, showPlayer: keepPlayerVisible);
      return;
    }
    await ref
        .read(devotionalListeningControllerProvider.notifier)
        .stopIfDifferentDevotional(activeDevotionalId);
  }

  Future<void> _handleListenTrigger(Devotional devotional) async {
    final controller = ref.read(devotionalListeningControllerProvider.notifier);
    await controller.togglePlayback(devotional);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);

    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(
        ref
            .read(devotionalListeningControllerProvider.notifier)
            .handleAppBackgrounded(),
      );
    }
  }

  Future<void> _handleListeningCompletion(String devotionalId) async {
    if (_isHandlingListeningCompletion) {
      return;
    }

    _isHandlingListeningCompletion = true;
    try {
      final readerState = ref.read(devotionalFeedReaderControllerProvider);
      if (readerState.activeDevotionalId != devotionalId) {
        ref
            .read(devotionalListeningControllerProvider.notifier)
            .acknowledgeCompletion();
        return;
      }

      await ref
          .read(devotionalFeedReaderControllerProvider.notifier)
          .reportReadComplete();

      final nextIndex = await ref
          .read(devotionalFeedReaderControllerProvider.notifier)
          .resolveNextIndex();
      if (!mounted) {
        return;
      }

      ref
          .read(devotionalListeningControllerProvider.notifier)
          .acknowledgeCompletion();

      if (nextIndex == null) {
        await ref.read(devotionalListeningControllerProvider.notifier).stop();
        return;
      }

      final nextItems = ref
          .read(devotionalFeedProviderForMode(widget.readerArgs.feedMode))
          .items;
      if (nextIndex < 0 || nextIndex >= nextItems.length) {
        return;
      }

      _pendingAutoPlayDevotionalId = nextItems[nextIndex].id;
      await _pageController.animateToPage(
        nextIndex,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
      );
    } finally {
      _isHandlingListeningCompletion = false;
    }
  }

  void _clearEdgeTransition() {
    _edgeResolveToken += 1;
    _isResolvingEdgeTarget = false;
    _edgeDirection = null;
    _edgeTargetIndex = null;
    _edgeDragOffset = 0;
  }

  double _basePagePixels(int activeIndex) {
    return activeIndex * _viewportDimension;
  }

  void _restoreCurrentPage(int activeIndex) {
    if (_pageController.hasClients) {
      _pageController.jumpTo(_basePagePixels(activeIndex));
    }
    _clearEdgeTransition();
  }

  void _applyEdgePreview(int activeIndex) {
    if (!_pageController.hasClients) {
      return;
    }
    final viewport = _viewportDimension;
    final maxPixels = math.max(
      0.0,
      (ref
                  .read(
                    devotionalFeedProviderForMode(widget.readerArgs.feedMode),
                  )
                  .items
                  .length -
              1) *
          viewport,
    );
    final previewPixels = (_basePagePixels(activeIndex) + _edgeDragOffset)
        .clamp(0.0, maxPixels);
    _pageController.jumpTo(previewPixels);
  }

  Future<void> _ensureEdgeTarget(
    _ReaderEdgeDirection direction, {
    required int activeIndex,
  }) async {
    if (_isSettlingPage) {
      return;
    }

    if (_edgeDirection != null && _edgeDirection != direction) {
      _restoreCurrentPage(activeIndex);
    }

    if (_edgeTargetIndex != null && _edgeDirection == direction) {
      return;
    }

    if (direction == _ReaderEdgeDirection.previous) {
      final previousIndex = ref
          .read(devotionalFeedReaderControllerProvider.notifier)
          .resolvePreviousIndex();
      if (previousIndex == null) {
        _clearEdgeTransition();
        return;
      }
      _edgeDirection = direction;
      _edgeTargetIndex = previousIndex;
      return;
    }

    final loadedItems = ref
        .read(devotionalFeedProviderForMode(widget.readerArgs.feedMode))
        .items;
    final immediateNextIndex = activeIndex + 1;
    if (immediateNextIndex < loadedItems.length) {
      _edgeDirection = direction;
      _edgeTargetIndex = immediateNextIndex;
      return;
    }

    if (_isResolvingEdgeTarget) {
      return;
    }

    _isResolvingEdgeTarget = true;
    final resolveToken = ++_edgeResolveToken;
    try {
      final nextIndex = await ref
          .read(devotionalFeedReaderControllerProvider.notifier)
          .resolveNextIndex();
      if (!mounted || resolveToken != _edgeResolveToken) {
        return;
      }
      final readerState = ref.read(devotionalFeedReaderControllerProvider);
      if (readerState.activeIndex != activeIndex || nextIndex == null) {
        if (nextIndex == null) {
          _clearEdgeTransition();
        }
        return;
      }
      _edgeDirection = direction;
      _edgeTargetIndex = nextIndex;
    } finally {
      if (resolveToken == _edgeResolveToken) {
        _isResolvingEdgeTarget = false;
      }
    }
  }

  void _handleOverscroll(
    String devotionalId,
    OverscrollNotification notification,
  ) {
    if (_isSettlingPage) {
      return;
    }

    final readerState = ref.read(devotionalFeedReaderControllerProvider);
    if (readerState.activeDevotionalId != devotionalId) {
      return;
    }

    final overscroll = notification.overscroll;
    if (overscroll == 0) {
      return;
    }

    final direction = overscroll > 0
        ? _ReaderEdgeDirection.next
        : _ReaderEdgeDirection.previous;
    final metrics = notification.metrics;
    final atBoundary = direction == _ReaderEdgeDirection.next
        ? metrics.pixels >= metrics.maxScrollExtent
        : metrics.pixels <= metrics.minScrollExtent;
    if (!atBoundary) {
      _restoreCurrentPage(readerState.activeIndex);
      return;
    }

    final scrollController = _scrollControllers[devotionalId];
    if (scrollController != null && scrollController.hasClients) {
      final boundary = direction == _ReaderEdgeDirection.next
          ? scrollController.position.maxScrollExtent
          : scrollController.position.minScrollExtent;
      if (scrollController.position.pixels != boundary) {
        scrollController.jumpTo(boundary);
      }
    }

    unawaited(
      _ensureEdgeTarget(direction, activeIndex: readerState.activeIndex),
    );
    if (_edgeDirection != direction || _edgeTargetIndex == null) {
      return;
    }

    final viewport = _viewportDimension;
    final minOffset = direction == _ReaderEdgeDirection.previous
        ? -viewport
        : 0.0;
    final maxOffset = direction == _ReaderEdgeDirection.next ? viewport : 0.0;
    _edgeDragOffset = (_edgeDragOffset + overscroll).clamp(
      minOffset,
      maxOffset,
    );
    _applyEdgePreview(readerState.activeIndex);
  }

  Future<void> _settleEdgeTransition({
    required int activeIndex,
    required ScrollEndNotification notification,
  }) async {
    if (_isSettlingPage) {
      return;
    }

    final targetIndex = _edgeTargetIndex;
    final direction = _edgeDirection;
    final viewport = _viewportDimension;
    if (targetIndex == null || direction == null || viewport <= 0) {
      _restoreCurrentPage(activeIndex);
      return;
    }

    final travelFraction = _edgeDragOffset.abs() / viewport;
    final primaryVelocity =
        notification.dragDetails?.velocity.pixelsPerSecond.dy ?? 0.0;
    final directionalVelocity = direction == _ReaderEdgeDirection.next
        ? -primaryVelocity
        : primaryVelocity;
    final shouldComplete =
        travelFraction >= _readerPageSettleThreshold ||
        directionalVelocity >= _readerPageSettleVelocity;

    _isSettlingPage = true;
    try {
      await _pageController.animateToPage(
        shouldComplete ? targetIndex : activeIndex,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    } finally {
      _isSettlingPage = false;
      if (mounted) {
        _clearEdgeTransition();
      }
    }
  }

  bool _onScrollNotification(
    String devotionalId,
    ScrollNotification notification,
  ) {
    final readerState = ref.read(devotionalFeedReaderControllerProvider);
    if (readerState.activeDevotionalId != devotionalId) {
      return false;
    }

    final maxExtent = notification.metrics.maxScrollExtent;
    if (maxExtent > 0) {
      final progress = notification.metrics.pixels / maxExtent;
      if (progress >= 0.75) {
        unawaited(
          ref
              .read(devotionalFeedReaderControllerProvider.notifier)
              .reportReadComplete(),
        );
      }
    }

    if (notification is OverscrollNotification) {
      _handleOverscroll(devotionalId, notification);
    }

    if (notification is ScrollEndNotification && _edgeDragOffset != 0) {
      unawaited(
        _settleEdgeTransition(
          activeIndex: readerState.activeIndex,
          notification: notification,
        ),
      );
    }

    return false;
  }

  Future<void> _showReportSheet() async {
    final l10n = context.l10n;
    final detailController = TextEditingController();

    final reason = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: AppColors.midnightFaith,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) {
        final options = [
          ('INAPPROPRIATE', l10n.devotionalReportInappropriate),
          ('OFFENSIVE', l10n.devotionalReportOffensive),
          ('SEXUAL', l10n.devotionalReportSexual),
          ('VIOLENCE', l10n.devotionalReportViolence),
          ('SPAM', l10n.devotionalReportSpam),
          ('INAPPROPRIATE_IMAGE', l10n.devotionalReportImage),
          ('MISLEADING', l10n.devotionalReportMisleading),
          ('OTHER', l10n.devotionalReportOther),
        ];
        final mediaQuery = MediaQuery.of(context);

        return SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: mediaQuery.size.height * 0.82,
            ),
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(
                AppSpacing.lg,
                AppSpacing.md,
                AppSpacing.lg,
                mediaQuery.viewInsets.bottom + AppSpacing.lg,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.devotionalReportTitle,
                    style: AppTextStyles.headline3.copyWith(
                      color: AppColors.pureWhite,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  ...options.map(
                    (option) => ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        option.$2,
                        style: AppTextStyles.bodyMedium.copyWith(
                          color: AppColors.pureWhite,
                        ),
                      ),
                      onTap: () => Navigator.of(context).pop(option.$1),
                    ),
                  ),
                  TextField(
                    controller: detailController,
                    minLines: 2,
                    maxLines: 4,
                    decoration: InputDecoration(
                      hintText: l10n.devotionalReportDetailsHint,
                      filled: true,
                      fillColor: AppColors.inputBackground,
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(AppBorderRadius.md),
                        borderSide: BorderSide(
                          color: AppColors.inputBorder.withValues(alpha: 0.7),
                        ),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(AppBorderRadius.md),
                        borderSide: const BorderSide(
                          color: AppColors.holyGold,
                          width: 1.2,
                        ),
                      ),
                    ),
                    style: AppTextStyles.bodyMedium.copyWith(
                      color: AppColors.pureWhite,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.md),
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton(
                      onPressed: () =>
                          Navigator.of(context).pop('WITH_DETAILS'),
                      child: Text(l10n.saveAction),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
    detailController.dispose();

    if (!mounted || reason == null) {
      return;
    }

    final success = await ref
        .read(devotionalFeedReaderControllerProvider.notifier)
        .report(
          reason: reason == 'WITH_DETAILS' ? 'OTHER' : reason,
          details: detailController.text.trim(),
        );
    if (!mounted) {
      return;
    }

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          success
              ? context.l10n.devotionalReportSuccess
              : context.l10n.devotionalsSaveError,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final readerState = ref.watch(devotionalFeedReaderControllerProvider);
    final feedState = ref.watch(
      devotionalFeedProviderForMode(widget.readerArgs.feedMode),
    );
    final listeningState = ref.watch(devotionalListeningControllerProvider);
    final currentUserId = ref.watch(
      authControllerProvider.select((state) => state.user?.id),
    );

    ref.listen<String?>(
      devotionalFeedReaderControllerProvider.select(
        (state) => state.readCompleteJustSucceededId,
      ),
      (_, devotionalId) {
        if (devotionalId == null) {
          return;
        }
        ref
            .read(devotionalFeedReaderControllerProvider.notifier)
            .acknowledgeReadComplete();
        if (widget.readerArgs.feedMode == DevotionalFeedMode.forYou) {
          ref.read(forYouFeedControllerProvider.notifier).refreshHeader();
        }
      },
    );

    ref.listen<String?>(
      devotionalListeningControllerProvider.select(
        (state) => state.completedDevotionalId,
      ),
      (_, devotionalId) {
        if (devotionalId == null) {
          return;
        }

        unawaited(_handleListeningCompletion(devotionalId));
      },
    );

    ref.listen<DevotionalListeningState>(
      devotionalListeningControllerProvider,
      (previous, next) {
        if (!mounted) {
          return;
        }

        final becameDisabled =
            previous?.status != DevotionalListeningStatus.disabled &&
            next.status == DevotionalListeningStatus.disabled;
        final becameError =
            previous?.status != DevotionalListeningStatus.error &&
            next.status == DevotionalListeningStatus.error;
        if (!becameDisabled && !becameError) {
          return;
        }

        final message = becameDisabled
            ? (next.unavailableMessage ??
                  context.l10n.devotionalListeningComingSoon)
            : (next.errorMessage ?? context.l10n.devotionalListeningError);
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(message)));
      },
    );

    if (feedState.items.isEmpty &&
        readerState.status == DevotionalFeedReaderStatus.loading) {
      return const Scaffold(
        backgroundColor: AppColors.midnightFaith,
        body: Center(
          child: CircularProgressIndicator(color: AppColors.holyGold),
        ),
      );
    }

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: _readerOverlayStyle,
      child: Scaffold(
        backgroundColor: AppColors.midnightFaith,
        extendBodyBehindAppBar: true,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          foregroundColor: AppColors.pureWhite,
          surfaceTintColor: Colors.transparent,
          elevation: 0,
          scrolledUnderElevation: 0,
          systemOverlayStyle: _readerOverlayStyle,
          leading: const BackButton(),
        ),
        body: SafeArea(
          top: false,
          bottom: false,
          child: PageView.builder(
            key: const Key('public-feed-reader-page-view'),
            controller: _pageController,
            physics: const NeverScrollableScrollPhysics(),
            scrollDirection: Axis.vertical,
            onPageChanged: _handlePageChanged,
            itemCount: feedState.items.length,
            itemBuilder: (context, index) {
              final feedItem = feedState.items[index];
              final fullDevotional =
                  readerState.devotionalFor(feedItem.id) ?? feedItem;
              final commentsState = ref.watch(
                devotionalCommentsControllerProvider,
              );
              final pageListeningState =
                  readerState.activeDevotionalId == feedItem.id
                  ? listeningState
                  : DevotionalListeningState(
                      configLoaded: listeningState.configLoaded,
                      enabled: listeningState.enabled,
                      unavailableMessage: listeningState.unavailableMessage,
                    );
              final commentCount = commentsState.devotionalId == feedItem.id
                  ? commentsState.total
                  : fullDevotional.commentsCount;
              final page = _PublicReaderPage(
                key: Key('public-feed-reader-page-${feedItem.id}'),
                devotional: fullDevotional,
                commentCount: commentCount,
                scrollController: _scrollControllerFor(feedItem.id),
                isLoading:
                    readerState.activeDevotionalId == feedItem.id &&
                    readerState.status == DevotionalFeedReaderStatus.loading &&
                    readerState.devotionalFor(feedItem.id) == null,
                onScrollNotification: (notification) =>
                    _onScrollNotification(feedItem.id, notification),
                onToggleLike: () => ref
                    .read(devotionalFeedReaderControllerProvider.notifier)
                    .toggleLike(),
                onToggleSave: () => ref
                    .read(devotionalFeedReaderControllerProvider.notifier)
                    .toggleSave(),
                onOpenComments: _openComments,
                onShare: () => _share(fullDevotional),
                onReport: _showReportSheet,
                onOpenAuthor: () => _openAuthor(fullDevotional),
                onToggleFollow: () => _toggleFollow(fullDevotional),
                onOpenReference: _openReferencePreview,
                listeningState: pageListeningState,
                onListenTrigger: () => _handleListenTrigger(fullDevotional),
                onPlayerPrimaryAction: () =>
                    _handleListenTrigger(fullDevotional),
                onHideListeningPlayer: () => ref
                    .read(devotionalListeningControllerProvider.notifier)
                    .hidePlayer(),
                isTogglingLike:
                    readerState.activeDevotionalId == feedItem.id &&
                    readerState.isTogglingLike,
                isTogglingSave:
                    readerState.activeDevotionalId == feedItem.id &&
                    readerState.isTogglingSave,
                isTogglingFollow:
                    readerState.activeDevotionalId == feedItem.id &&
                    _isTogglingFollow,
                showFollowAction: currentUserId != fullDevotional.author.id,
                heroTag:
                    widget.readerArgs.heroTag != null &&
                        widget.readerArgs.initialDevotionalId == feedItem.id &&
                        readerState.activeDevotionalId == feedItem.id
                    ? widget.readerArgs.heroTag
                    : null,
              );

              return page;
            },
          ),
        ),
      ),
    );
  }
}

class _PublicReaderPage extends StatelessWidget {
  const _PublicReaderPage({
    super.key,
    required this.devotional,
    required this.commentCount,
    required this.scrollController,
    required this.onScrollNotification,
    required this.onToggleLike,
    required this.onToggleSave,
    required this.onOpenComments,
    required this.onShare,
    required this.onReport,
    required this.onOpenAuthor,
    required this.onToggleFollow,
    required this.onOpenReference,
    required this.listeningState,
    required this.onListenTrigger,
    required this.onPlayerPrimaryAction,
    required this.onHideListeningPlayer,
    required this.isLoading,
    required this.isTogglingLike,
    required this.isTogglingSave,
    required this.isTogglingFollow,
    required this.showFollowAction,
    this.heroTag,
  });

  final Devotional devotional;
  final int commentCount;
  final ScrollController scrollController;
  final bool Function(ScrollNotification notification) onScrollNotification;
  final VoidCallback onToggleLike;
  final VoidCallback onToggleSave;
  final VoidCallback onOpenComments;
  final VoidCallback onShare;
  final VoidCallback onReport;
  final VoidCallback onOpenAuthor;
  final VoidCallback onToggleFollow;
  final Future<void> Function(DevotionalVerseReference reference)
  onOpenReference;
  final DevotionalListeningState listeningState;
  final VoidCallback onListenTrigger;
  final VoidCallback onPlayerPrimaryAction;
  final VoidCallback onHideListeningPlayer;
  final bool isLoading;
  final bool isTogglingLike;
  final bool isTogglingSave;
  final bool isTogglingFollow;
  final bool showFollowAction;
  final String? heroTag;

  @override
  Widget build(BuildContext context) {
    final previewReferences = devotionalPreviewReferences(devotional);
    final continuityLabel = devotionalDetailContinuityLabel(
      context.l10n,
      devotional,
    );
    final hasCoverImage =
        devotional.coverImageUrl != null &&
        devotional.coverImageUrl!.isNotEmpty;
    final topInset = MediaQuery.paddingOf(context).top;
    final rail = _PublicReaderActionRail(
      devotional: devotional,
      commentCount: commentCount,
      isTogglingLike: isTogglingLike,
      isTogglingSave: isTogglingSave,
      onToggleLike: onToggleLike,
      onToggleSave: onToggleSave,
      onOpenComments: onOpenComments,
      onShare: onShare,
      onReport: onReport,
    );

    final body = Stack(
      children: [
        Positioned.fill(
          child: NotificationListener<ScrollNotification>(
            onNotification: onScrollNotification,
            child: SingleChildScrollView(
              key: Key('public-feed-reader-scroll-${devotional.id}'),
              controller: scrollController,
              physics: const ClampingScrollPhysics(
                parent: AlwaysScrollableScrollPhysics(),
              ),
              padding: const EdgeInsets.only(bottom: 168),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (hasCoverImage)
                    _PublicReaderHero(
                      imageUrl: devotional.coverImageUrl!,
                      focusY: devotional.coverImageFocusY,
                    )
                  else
                    const SizedBox(height: 124),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.lg,
                      AppSpacing.md,
                      92,
                      AppSpacing.xl,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          devotional.title,
                          style: AppTextStyles.headline2.copyWith(
                            color: AppColors.pureWhite,
                            fontWeight: FontWeight.w800,
                            height: 1.16,
                          ),
                        ),
                        const SizedBox(height: AppSpacing.md),
                        InkWell(
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              Expanded(
                                child: InkWell(
                                  onTap: onOpenAuthor,
                                  borderRadius: BorderRadius.circular(
                                    AppBorderRadius.md,
                                  ),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 2,
                                    ),
                                    child: Row(
                                      children: [
                                        CircleAvatar(
                                          radius: 18,
                                          backgroundColor: AppColors.holyGold
                                              .withValues(alpha: 0.18),
                                          backgroundImage:
                                              devotional.author.avatarUrl !=
                                                      null &&
                                                  devotional
                                                      .author
                                                      .avatarUrl!
                                                      .isNotEmpty
                                              ? CachedNetworkImageProvider(
                                                  devotional.author.avatarUrl!,
                                                )
                                              : null,
                                          child:
                                              devotional.author.avatarUrl ==
                                                      null ||
                                                  devotional
                                                      .author
                                                      .avatarUrl!
                                                      .isEmpty
                                              ? Text(
                                                  devotional
                                                          .author
                                                          .name
                                                          .isNotEmpty
                                                      ? devotional
                                                            .author
                                                            .name
                                                            .characters
                                                            .first
                                                            .toUpperCase()
                                                      : '?',
                                                  style: AppTextStyles
                                                      .bodyMedium
                                                      .copyWith(
                                                        color:
                                                            AppColors.holyGold,
                                                        fontWeight:
                                                            FontWeight.w700,
                                                      ),
                                                )
                                              : null,
                                        ),
                                        const SizedBox(width: AppSpacing.sm),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                devotional.author.name,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: AppTextStyles.bodyMedium
                                                    .copyWith(
                                                      color: AppColors.holyGold,
                                                      fontWeight:
                                                          FontWeight.w600,
                                                    ),
                                              ),
                                              if (devotional.author.handle !=
                                                      null &&
                                                  devotional
                                                      .author
                                                      .handle!
                                                      .isNotEmpty)
                                                Text(
                                                  '@${devotional.author.handle}',
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: AppTextStyles.bodySmall
                                                      .copyWith(
                                                        color:
                                                            AppColors.softMist,
                                                      ),
                                                ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              if (showFollowAction) ...[
                                const SizedBox(width: AppSpacing.sm),
                                _InlineFollowButton(
                                  following: devotional.author.following,
                                  isLoading: isTogglingFollow,
                                  onPressed: onToggleFollow,
                                ),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(height: AppSpacing.md),
                        _ReferenceListenRow(
                          references: previewReferences,
                          listeningState: listeningState,
                          onOpenReference: onOpenReference,
                          onTriggerTap: onListenTrigger,
                        ),
                        if (continuityLabel != null) ...[
                          const SizedBox(height: AppSpacing.md),
                          Text(
                            continuityLabel,
                            style: AppTextStyles.bodyMedium.copyWith(
                              color: AppColors.softMist.withValues(alpha: 0.9),
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                        const SizedBox(height: AppSpacing.lg),
                        if (isLoading)
                          const Center(
                            child: Padding(
                              padding: EdgeInsets.symmetric(
                                vertical: AppSpacing.xxl,
                              ),
                              child: CircularProgressIndicator(
                                color: AppColors.holyGold,
                              ),
                            ),
                          )
                        else if (devotional.content == null ||
                            devotional.content!.isEmpty)
                          Text(
                            context.l10n.devotionalsContentMissing,
                            style: AppTextStyles.bodyMedium.copyWith(
                              color: AppColors.softMist,
                            ),
                          )
                        else
                          DevotionalReadingScaleGesture(
                            builder: (context, textScale) =>
                                DevotionalContentView(
                                  content: devotional.content!,
                                  emphasizeLeadingParagraph: true,
                                  textScale: textScale,
                                ),
                          ),
                        const SizedBox(height: AppSpacing.xl),
                        Text(
                          context.l10n.devotionalReflectionPrompt,
                          style: AppTextStyles.bodyMedium.copyWith(
                            color: AppColors.softMist.withValues(alpha: 0.92),
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (listeningState.isPlayerVisible && listeningState.hasActiveSession)
          Positioned(
            top: topInset + kToolbarHeight + AppSpacing.sm,
            left: AppSpacing.lg,
            right: AppSpacing.lg + 72,
            child: _FloatingDevotionalPlayer(
              devotional: devotional,
              references: previewReferences,
              state: listeningState,
              onPrimaryAction: onPlayerPrimaryAction,
              onHide: onHideListeningPlayer,
            ),
          ),
        PositionedDirectional(
          end: AppSpacing.sm,
          bottom: AppSpacing.lg,
          child: rail,
        ),
      ],
    );

    if (heroTag == null) {
      return body;
    }

    return Hero(
      tag: heroTag!,
      child: Material(color: Colors.transparent, child: body),
    );
  }
}

class _ReferenceListenRow extends StatelessWidget {
  const _ReferenceListenRow({
    required this.references,
    required this.listeningState,
    required this.onOpenReference,
    required this.onTriggerTap,
  });

  final List<DevotionalVerseReference> references;
  final DevotionalListeningState listeningState;
  final Future<void> Function(DevotionalVerseReference reference)
  onOpenReference;
  final VoidCallback onTriggerTap;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: references.isEmpty
              ? const SizedBox.shrink()
              : DevotionalReferenceLinks(
                  references: references,
                  onTap: (reference) {
                    onOpenReference(reference);
                  },
                ),
        ),
        const SizedBox(width: AppSpacing.sm),
        _ReferenceListenTrigger(state: listeningState, onTap: onTriggerTap),
      ],
    );
  }
}

class _ReferenceListenTrigger extends StatelessWidget {
  const _ReferenceListenTrigger({required this.state, required this.onTap});

  final DevotionalListeningState state;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final isPlaying = state.status == DevotionalListeningStatus.playing;
    final isBuffering = state.status == DevotionalListeningStatus.buffering;
    final isLoading = state.status == DevotionalListeningStatus.loading;
    final isPaused = state.status == DevotionalListeningStatus.paused;
    final isHiddenActive = !state.isPlayerVisible && state.hasActiveSession;

    final icon = isPlaying && !isHiddenActive
        ? Icons.pause_rounded
        : isHiddenActive
        ? Icons.graphic_eq_rounded
        : isPaused
        ? Icons.play_arrow_rounded
        : Icons.play_arrow_rounded;
    final backgroundColor =
        isPlaying || isPaused || isLoading || isBuffering || isHiddenActive
        ? AppColors.holyGold
        : AppColors.pureWhite.withValues(alpha: 0.1);
    final foregroundColor =
        isPlaying || isPaused || isLoading || isBuffering || isHiddenActive
        ? AppColors.midnightFaithDark
        : AppColors.holyGold;

    return Material(
      color: backgroundColor,
      borderRadius: BorderRadius.circular(AppBorderRadius.full),
      elevation: isHiddenActive ? 4 : 0,
      shadowColor: Colors.black.withValues(alpha: 0.22),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppBorderRadius.full),
        child: SizedBox(
          width: 36,
          height: 36,
          child: Center(
            child: isLoading || isBuffering
                ? SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: foregroundColor,
                    ),
                  )
                : Icon(icon, size: 18, color: foregroundColor),
          ),
        ),
      ),
    );
  }
}

class _FloatingDevotionalPlayer extends StatelessWidget {
  const _FloatingDevotionalPlayer({
    required this.devotional,
    required this.references,
    required this.state,
    required this.onPrimaryAction,
    required this.onHide,
  });

  final Devotional devotional;
  final List<DevotionalVerseReference> references;
  final DevotionalListeningState state;
  final VoidCallback onPrimaryAction;
  final VoidCallback onHide;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final isPlaying = state.status == DevotionalListeningStatus.playing;
    final isBuffering = state.status == DevotionalListeningStatus.buffering;
    final isLoading = state.status == DevotionalListeningStatus.loading;
    final primaryReference = references.isNotEmpty
        ? references.first.referenceLabel
        : null;
    final footerMessage = switch (state.status) {
      DevotionalListeningStatus.loading => l10n.devotionalListeningLoading,
      DevotionalListeningStatus.buffering => l10n.devotionalListeningBuffering,
      _ => l10n.devotionalListeningAiDisclosure,
    };

    return LayoutBuilder(
      builder: (context, constraints) {
        final compactFooter = constraints.maxWidth < 320;

        return Material(
          color: AppColors.midnightFaithDark.withValues(alpha: 0.88),
          elevation: 14,
          shadowColor: Colors.black.withValues(alpha: 0.28),
          borderRadius: BorderRadius.circular(AppBorderRadius.lg),
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppBorderRadius.lg),
              border: Border.all(
                color: AppColors.pureWhite.withValues(alpha: 0.1),
              ),
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  AppColors.midnightFaithDark.withValues(alpha: 0.96),
                  AppColors.midnightFaith.withValues(alpha: 0.92),
                ],
              ),
            ),
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.md,
              AppSpacing.sm,
              AppSpacing.sm,
              AppSpacing.sm,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: AppColors.holyGold.withValues(alpha: 0.18),
                        borderRadius: BorderRadius.circular(
                          AppBorderRadius.full,
                        ),
                      ),
                      child: Center(
                        child: isLoading || isBuffering
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: AppColors.holyGold,
                                ),
                              )
                            : Icon(
                                isPlaying
                                    ? Icons.pause_rounded
                                    : Icons.play_arrow_rounded,
                                color: AppColors.holyGold,
                                size: 18,
                              ),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (primaryReference != null &&
                              primaryReference.isNotEmpty)
                            Text(
                              primaryReference,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppTextStyles.labelSmall.copyWith(
                                color: AppColors.holyGold,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          Text(
                            devotional.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTextStyles.bodyMedium.copyWith(
                              color: AppColors.pureWhite,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      onPressed: onPrimaryAction,
                      tooltip: isPlaying
                          ? l10n.devotionalListeningPause
                          : l10n.devotionalListeningPlay,
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(
                        width: 32,
                        height: 32,
                      ),
                      icon: Icon(
                        isPlaying
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                        color: AppColors.pureWhite,
                      ),
                    ),
                    const SizedBox(width: 2),
                    IconButton(
                      onPressed: onHide,
                      tooltip: l10n.devotionalListeningHide,
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(
                        width: 32,
                        height: 32,
                      ),
                      icon: const Icon(
                        Icons.keyboard_arrow_up_rounded,
                        color: AppColors.pureWhite,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: AppSpacing.sm),
                ClipRRect(
                  borderRadius: BorderRadius.circular(AppBorderRadius.full),
                  child: LinearProgressIndicator(
                    minHeight: 4,
                    value: state.hasProgress ? state.progressValue : null,
                    backgroundColor: AppColors.pureWhite.withValues(
                      alpha: 0.12,
                    ),
                    valueColor: const AlwaysStoppedAnimation<Color>(
                      AppColors.holyGold,
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                if (compactFooter) ...[
                  Text(
                    footerMessage,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: AppTextStyles.labelSmall.copyWith(
                      color: AppColors.softMist.withValues(alpha: 0.82),
                      height: 1.2,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      Text(
                        _formatDuration(state.position),
                        style: AppTextStyles.labelSmall.copyWith(
                          color: AppColors.softMist.withValues(alpha: 0.88),
                        ),
                      ),
                      const Spacer(),
                      Text(
                        _formatDuration(state.duration),
                        style: AppTextStyles.labelSmall.copyWith(
                          color: AppColors.softMist.withValues(alpha: 0.88),
                        ),
                      ),
                    ],
                  ),
                ] else
                  Row(
                    children: [
                      Text(
                        _formatDuration(state.position),
                        style: AppTextStyles.labelSmall.copyWith(
                          color: AppColors.softMist.withValues(alpha: 0.88),
                        ),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(
                        child: Text(
                          footerMessage,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: AppTextStyles.labelSmall.copyWith(
                            color: AppColors.softMist.withValues(alpha: 0.82),
                          ),
                        ),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      Text(
                        _formatDuration(state.duration),
                        style: AppTextStyles.labelSmall.copyWith(
                          color: AppColors.softMist.withValues(alpha: 0.88),
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

String _formatDuration(Duration duration) {
  final minutes = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
  final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
  return '$minutes:$seconds';
}

class _PublicReaderHero extends StatelessWidget {
  const _PublicReaderHero({required this.imageUrl, required this.focusY});

  final String imageUrl;
  final double focusY;

  @override
  Widget build(BuildContext context) {
    final topInset = MediaQuery.paddingOf(context).top;

    return SizedBox(
      height: topInset + kToolbarHeight + 244,
      width: double.infinity,
      child: Stack(
        fit: StackFit.expand,
        children: [
          CachedNetworkImage(
            key: const Key('public-feed-reader-hero-image'),
            imageUrl: imageUrl,
            fit: BoxFit.cover,
            alignment: Alignment(0, focusY),
            errorWidget: (context, url, error) =>
                Container(color: AppColors.midnightFaithDark),
          ),
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                stops: const [0, 0.32, 0.78, 1],
                colors: [
                  Colors.black.withValues(alpha: 0.48),
                  Colors.black.withValues(alpha: 0.18),
                  AppColors.midnightFaith.withValues(alpha: 0.9),
                  AppColors.midnightFaith,
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _InlineFollowButton extends StatelessWidget {
  const _InlineFollowButton({
    required this.following,
    required this.isLoading,
    required this.onPressed,
  });

  final bool following;
  final bool isLoading;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final child = isLoading
        ? SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              valueColor: AlwaysStoppedAnimation<Color>(
                following ? AppColors.holyGold : AppColors.midnightFaithDark,
              ),
            ),
          )
        : Text(
            following
                ? context.l10n.creatorProfileFollowing
                : context.l10n.creatorProfileFollow,
          );

    final buttonStyle = following
        ? OutlinedButton.styleFrom(
            foregroundColor: AppColors.holyGold,
            side: BorderSide(color: AppColors.holyGold.withValues(alpha: 0.58)),
            backgroundColor: AppColors.holyGold.withValues(alpha: 0.08),
            minimumSize: const Size(0, 34),
            padding: const EdgeInsets.symmetric(horizontal: 14),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppBorderRadius.full),
            ),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            visualDensity: VisualDensity.compact,
            textStyle: AppTextStyles.labelMedium.copyWith(
              fontWeight: FontWeight.w700,
            ),
          )
        : FilledButton.styleFrom(
            backgroundColor: AppColors.holyGold,
            foregroundColor: AppColors.midnightFaithDark,
            minimumSize: const Size(0, 34),
            padding: const EdgeInsets.symmetric(horizontal: 14),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppBorderRadius.full),
            ),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            visualDensity: VisualDensity.compact,
            textStyle: AppTextStyles.labelMedium.copyWith(
              fontWeight: FontWeight.w700,
            ),
          );

    return ConstrainedBox(
      constraints: const BoxConstraints(minWidth: 84, maxWidth: 112),
      child: following
          ? OutlinedButton(
              onPressed: isLoading ? null : onPressed,
              style: buttonStyle,
              child: child,
            )
          : FilledButton(
              onPressed: isLoading ? null : onPressed,
              style: buttonStyle,
              child: child,
            ),
    );
  }
}

class _PublicReaderActionRail extends StatelessWidget {
  const _PublicReaderActionRail({
    required this.devotional,
    required this.commentCount,
    required this.isTogglingLike,
    required this.isTogglingSave,
    required this.onToggleLike,
    required this.onToggleSave,
    required this.onOpenComments,
    required this.onShare,
    required this.onReport,
  });

  final Devotional devotional;
  final int commentCount;
  final bool isTogglingLike;
  final bool isTogglingSave;
  final VoidCallback onToggleLike;
  final VoidCallback onToggleSave;
  final VoidCallback onOpenComments;
  final VoidCallback onShare;
  final VoidCallback onReport;

  @override
  Widget build(BuildContext context) {
    return Column(
      key: const Key('public-feed-reader-action-rail'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        _RailActionButton(
          key: const Key('public-feed-reader-save-button'),
          icon: devotional.saved
              ? Icons.bookmark_rounded
              : Icons.bookmark_border_rounded,
          count: devotional.saveCount,
          active: devotional.saved,
          isLoading: isTogglingSave,
          onTap: onToggleSave,
        ),
        const SizedBox(height: AppSpacing.sm),
        _RailActionButton(
          key: const Key('public-feed-reader-like-button'),
          icon: devotional.liked
              ? Icons.favorite_rounded
              : Icons.favorite_border_rounded,
          count: devotional.likesCount,
          active: devotional.liked,
          isLoading: isTogglingLike,
          onTap: onToggleLike,
        ),
        const SizedBox(height: AppSpacing.sm),
        _RailActionButton(
          key: const Key('public-feed-reader-comment-button'),
          icon: Icons.chat_bubble_outline_rounded,
          count: commentCount,
          onTap: onOpenComments,
        ),
        const SizedBox(height: AppSpacing.sm),
        _RailActionButton(
          key: const Key('public-feed-reader-share-button'),
          icon: Icons.share_outlined,
          count: devotional.shareCount,
          onTap: onShare,
        ),
        const SizedBox(height: AppSpacing.sm),
        _RailOverflowButton(onReport: onReport),
      ],
    );
  }
}

class _RailActionButton extends StatelessWidget {
  const _RailActionButton({
    super.key,
    required this.icon,
    required this.count,
    required this.onTap,
    this.active = false,
    this.isLoading = false,
  });

  final IconData icon;
  final int count;
  final VoidCallback onTap;
  final bool active;
  final bool isLoading;

  @override
  Widget build(BuildContext context) {
    final color = active
        ? AppColors.holyGold
        : AppColors.pureWhite.withValues(alpha: 0.9);

    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(AppBorderRadius.full),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: AppSpacing.xs,
        ),
        child: Column(
          children: [
            if (isLoading)
              SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  valueColor: AlwaysStoppedAnimation<Color>(color),
                ),
              )
            else
              Icon(icon, color: color, size: 24),
            const SizedBox(height: 6),
            Text(
              count.toString(),
              style: AppTextStyles.labelSmall.copyWith(
                color: color,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _RailOverflowButton extends StatelessWidget {
  const _RailOverflowButton({required this.onReport});

  final VoidCallback onReport;

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<_ReaderMenuAction>(
      key: const Key('public-feed-reader-report-button'),
      color: AppColors.midnightFaithDark,
      surfaceTintColor: Colors.transparent,
      tooltip: context.l10n.devotionalReportAction,
      onSelected: (value) {
        if (value == _ReaderMenuAction.report) {
          onReport();
        }
      },
      itemBuilder: (context) => [
        PopupMenuItem<_ReaderMenuAction>(
          value: _ReaderMenuAction.report,
          child: Row(
            children: [
              const Icon(Icons.flag_outlined, color: AppColors.pureWhite),
              const SizedBox(width: AppSpacing.sm),
              Text(
                context.l10n.devotionalReportAction,
                style: AppTextStyles.bodyMedium.copyWith(
                  color: AppColors.pureWhite,
                ),
              ),
            ],
          ),
        ),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: AppSpacing.xs,
        ),
        child: Icon(
          Icons.more_horiz_rounded,
          color: AppColors.pureWhite.withValues(alpha: 0.9),
          size: 24,
        ),
      ),
    );
  }
}

class _CommentsBottomSheet extends ConsumerStatefulWidget {
  const _CommentsBottomSheet({
    required this.commentController,
    required this.onSubmitComment,
  });

  final TextEditingController commentController;
  final Future<void> Function() onSubmitComment;

  @override
  ConsumerState<_CommentsBottomSheet> createState() =>
      _CommentsBottomSheetState();
}

class _CommentsBottomSheetState extends ConsumerState<_CommentsBottomSheet> {
  bool _isSubmitting = false;

  Future<void> _submit() async {
    if (_isSubmitting) {
      return;
    }
    setState(() {
      _isSubmitting = true;
    });
    try {
      await widget.onSubmitComment();
    } finally {
      if (mounted) {
        setState(() {
          _isSubmitting = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final commentsState = ref.watch(devotionalCommentsControllerProvider);

    return DraggableScrollableSheet(
      initialChildSize: 0.72,
      minChildSize: 0.42,
      maxChildSize: 0.95,
      expand: false,
      builder: (context, scrollController) {
        return AnimatedPadding(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          padding: EdgeInsets.only(
            bottom: MediaQuery.viewInsetsOf(context).bottom,
          ),
          child: DecoratedBox(
            key: const Key('public-feed-reader-comments-sheet'),
            decoration: const BoxDecoration(
              color: AppColors.midnightFaithDark,
              borderRadius: BorderRadius.vertical(
                top: Radius.circular(AppBorderRadius.xl),
              ),
            ),
            child: SafeArea(
              top: false,
              child: Column(
                children: [
                  Container(
                    width: 44,
                    height: 4,
                    margin: const EdgeInsets.only(top: AppSpacing.sm),
                    decoration: BoxDecoration(
                      color: AppColors.pureWhite.withValues(alpha: 0.18),
                      borderRadius: BorderRadius.circular(AppBorderRadius.full),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.lg,
                      AppSpacing.md,
                      AppSpacing.lg,
                      AppSpacing.sm,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            commentsState.total > 0
                                ? '${context.l10n.commentsLabel} (${commentsState.total})'
                                : context.l10n.commentsLabel,
                            style: AppTextStyles.headline3.copyWith(
                              color: AppColors.pureWhite,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: _CommentsList(
                      scrollController: scrollController,
                      commentsState: commentsState,
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.md,
                      AppSpacing.sm,
                      AppSpacing.md,
                      AppSpacing.md,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: widget.commentController,
                            minLines: 1,
                            maxLines: 3,
                            decoration: InputDecoration(
                              hintText: context.l10n.writeComment,
                              filled: true,
                              fillColor: AppColors.inputBackground,
                              hintStyle: AppTextStyles.bodyMedium.copyWith(
                                color: AppColors.inputPlaceholder.withValues(
                                  alpha: 0.82,
                                ),
                              ),
                              enabledBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(
                                  AppBorderRadius.lg,
                                ),
                                borderSide: BorderSide(
                                  color: AppColors.inputBorder.withValues(
                                    alpha: 0.7,
                                  ),
                                ),
                              ),
                              focusedBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(
                                  AppBorderRadius.lg,
                                ),
                                borderSide: const BorderSide(
                                  color: AppColors.holyGold,
                                  width: 1.2,
                                ),
                              ),
                            ),
                            style: AppTextStyles.bodyMedium.copyWith(
                              color: AppColors.pureWhite,
                            ),
                          ),
                        ),
                        const SizedBox(width: AppSpacing.sm),
                        Material(
                          color: AppColors.holyGold.withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(
                            AppBorderRadius.full,
                          ),
                          child: IconButton(
                            onPressed: _isSubmitting ? null : _submit,
                            icon: _isSubmitting
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: AppColors.holyGold,
                                    ),
                                  )
                                : const Icon(
                                    Icons.send_rounded,
                                    color: AppColors.holyGold,
                                  ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _CommentsList extends ConsumerWidget {
  const _CommentsList({
    required this.scrollController,
    required this.commentsState,
  });

  final ScrollController scrollController;
  final DevotionalCommentsState commentsState;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (commentsState.status == DevotionalCommentsStatus.loading &&
        commentsState.items.isEmpty) {
      return const Center(
        child: CircularProgressIndicator(color: AppColors.holyGold),
      );
    }

    if (commentsState.items.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              context.l10n.devotionalCommentsEmptyTitle,
              style: AppTextStyles.bodyMedium.copyWith(
                color: AppColors.pureWhite,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              context.l10n.devotionalCommentsEmptySubtitle,
              style: AppTextStyles.bodyMedium.copyWith(
                color: AppColors.softMist,
              ),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      );
    }

    return ListView.builder(
      controller: scrollController,
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.lg,
        0,
        AppSpacing.lg,
        AppSpacing.sm,
      ),
      itemCount: commentsState.items.length + 1,
      itemBuilder: (context, index) {
        if (index == commentsState.items.length) {
          if (commentsState.hasMore) {
            return Padding(
              padding: const EdgeInsets.only(top: AppSpacing.sm),
              child: Center(
                child: TextButton(
                  onPressed: commentsState.isFetchingMore
                      ? null
                      : () => ref
                            .read(devotionalCommentsControllerProvider.notifier)
                            .loadMore(),
                  child: commentsState.isFetchingMore
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: AppColors.holyGold,
                          ),
                        )
                      : const Text('Cargar más comentarios'),
                ),
              ),
            );
          }
          return const SizedBox(height: AppSpacing.sm);
        }

        final comment = commentsState.items[index];
        return _CommentCard(comment: comment);
      },
    );
  }
}

class _CommentCard extends StatelessWidget {
  const _CommentCard({required this.comment});

  final DevotionalComment comment;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: AppSpacing.sm),
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: BoxDecoration(
        color: AppColors.pureWhite.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(AppBorderRadius.md),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            comment.author.name,
            style: AppTextStyles.bodySmall.copyWith(color: AppColors.holyGold),
          ),
          const SizedBox(height: 4),
          Text(
            comment.content,
            style: AppTextStyles.bodyMedium.copyWith(
              color: AppColors.pureWhite.withValues(alpha: 0.9),
            ),
          ),
        ],
      ),
    );
  }
}
