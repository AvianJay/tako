import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:markdown/markdown.dart' as md;

import '../../app/app_controller.dart';
import '../../app/app_info.dart';
import '../../core/browser/browser_capability.dart';
import '../../core/chat/content_block.dart';
import '../../core/chat/message.dart';
import '../../core/den/den_client.dart';
import '../../core/on_device/on_device_capability.dart';
import '../../l10n/gen/app_localizations.dart';
import '../automation/automation_screen.dart';
import '../brand/tako_mark.dart';
import '../browser/browser_screen.dart';
import '../den/den_connect_screen.dart';
import '../render/message_markdown.dart';
import '../settings/on_device_models_screen.dart';
import '../settings/provider_editor.dart';
import '../settings/settings_screen.dart';
import 'chat_timeline.dart';
import 'draft_attachment_strip.dart';
import 'memory_chip.dart';
import 'message_image.dart';
import 'thinking_section.dart';
import 'tool_run_widgets.dart';
import 'tool_widgets.dart';

class ChatScreen extends ConsumerStatefulWidget {
  const ChatScreen({super.key});
  @override
  ConsumerState<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends ConsumerState<ChatScreen> {
  final _composer = TextEditingController();
  final _scroll = ScrollController();

  /// The last message on screen. Only its suggested replies can be sent.
  String? _latestId;
  final _focus = FocusNode();
  List<ChatMessage>? _timelinePath;
  List<ChatTimelineEntry> _timeline = const [];
  Map<String, int> _timelineIndices = const {};
  late final BrowserCapability _browser = ref
      .read(appControllerProvider)
      .services
      .browser;

  StreamSubscription<DenRun>? _finishedRuns;

  @override
  void initState() {
    super.initState();
    // Visible model sessions request the browser screen so the user can watch.
    _browser.onRequestOpen = _showBrowserForModel;
    _finishedRuns = ref
        .read(appControllerProvider)
        .den
        .finishedRuns
        .listen(_runFinished);
  }

  /// Says when the Den finished answering a chat that is not open.
  void _runFinished(DenRun run) {
    final app = ref.read(appControllerProvider);
    // Stopped runs were stopped by the person, who needs no notice.
    if (!mounted ||
        run.status == 'stopped' ||
        run.conversationId == app.conversation?.id) {
      return;
    }
    final l = AppLocalizations.of(context);
    var title =
        app.conversations
            .where((c) => c.id == run.conversationId)
            .firstOrNull
            ?.title ??
        run.title;
    if (title.trim().isEmpty) title = l.denRunUntitled;
    final failed = run.status == 'error';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          failed ? l.denRunFailedIn(title) : l.denRunFinishedIn(title),
        ),
        action: SnackBarAction(
          label: l.denRunOpen,
          onPressed: () {
            final current = ref.read(appControllerProvider);
            if (current.busy) return;
            _run(() => current.openConversation(run.conversationId));
          },
        ),
      ),
    );
  }

  @override
  void dispose() {
    unawaited(_finishedRuns?.cancel());
    if (_browser.onRequestOpen == _showBrowserForModel) {
      _browser.onRequestOpen = null;
    }
    _composer.dispose();
    _scroll.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _showBrowserForModel() {
    if (!mounted || _browser.viewMounted) return;
    _focus.unfocus();
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => const BrowserScreen(openedForModel: true),
        ),
      ),
    );
  }

  Future<void> _openLink(AppController app, Uri uri) => _run(() async {
    if (app.opensLinksInApp && isBrowserUrl(uri.toString())) {
      await openBrowserScreen(context, app, url: uri.toString());
    } else {
      await app.services.openLink(uri);
    }
  });

  Future<void> _run(Future<void> Function() action, {String? failure}) async {
    final l = AppLocalizations.of(context);
    try {
      await action();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(failure ?? l.operationFailed)));
      }
    }
  }

  void _insertKeyboardImage(KeyboardInsertedContent content) {
    final app = ref.read(appControllerProvider);
    final l = AppLocalizations.of(context);
    if (app.busy) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(l.attachmentBusy)));
      return;
    }
    _run(
      () => app.insertKeyboardImage(
        mimeType: content.mimeType,
        uri: content.uri,
        bytes: content.data,
      ),
      failure: l.imageUnavailable,
    );
  }

  Widget _attachmentMenu(AppController app, AppLocalizations l) {
    final entries = <(IconData, String, Future<void> Function())>[
      if (app.canCapturePhoto)
        (Icons.camera_alt_outlined, l.camera, app.capturePhoto),
      if (app.canAttachPhotos)
        (Icons.photo_library_outlined, l.photos, app.importPhotos),
      (Icons.attach_file_rounded, l.files, app.importAttachments),
    ];
    final rowHeight = math.max(
      64.0,
      MediaQuery.textScalerOf(context).scale(18) + 28,
    );
    return TextFieldTapRegion(
      child: MenuAnchor(
        // Keep every option above the composer, including while the IME is open.
        alignmentOffset: Offset(0, -(entries.length * rowHeight + 24)),
        style: MenuStyle(
          alignment: AlignmentDirectional.topStart,
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(vertical: 8),
          ),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
          ),
        ),
        menuChildren: [
          for (final (icon, label, action) in entries)
            MenuItemButton(
              style: ButtonStyle(
                fixedSize: WidgetStatePropertyAll(Size(230, rowHeight)),
                padding: const WidgetStatePropertyAll(
                  EdgeInsets.symmetric(horizontal: 16),
                ),
              ),
              leadingIcon: Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  shape: BoxShape.circle,
                ),
                child: Icon(icon, size: 24),
              ),
              onPressed: app.busy
                  ? null
                  : () => _run(action, failure: l.importFailed),
              child: Text(label),
            ),
        ],
        builder: (context, controller, child) => IconButton(
          tooltip: l.attach,
          icon: const Icon(Icons.add_rounded, size: 28),
          style: const ButtonStyle(
            fixedSize: WidgetStatePropertyAll(Size(48, 48)),
          ),
          onPressed: app.busy
              ? null
              : () =>
                    controller.isOpen ? controller.close() : controller.open(),
        ),
      ),
    );
  }

  Widget _composerPanel(AppController app, AppLocalizations l) {
    final media = MediaQuery.of(context);
    final color = Theme.of(context).colorScheme;
    final usableHeight =
        media.size.height -
        media.viewInsets.bottom -
        media.padding.vertical -
        kToolbarHeight;
    return SafeArea(
      top: false,
      minimum: EdgeInsets.only(bottom: media.viewInsets.bottom > 0 ? 6 : 8),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 840),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
            child: TextFieldTapRegion(
              child: AnimatedSize(
                duration: media.disableAnimations
                    ? Duration.zero
                    : const Duration(milliseconds: 180),
                curve: Curves.easeOutCubic,
                alignment: Alignment.bottomCenter,
                child: Container(
                  key: const ValueKey('chat-composer'),
                  constraints: BoxConstraints(
                    maxHeight: (usableHeight - 24).clamp(100.0, 360.0),
                  ),
                  padding: const EdgeInsets.all(6),
                  decoration: BoxDecoration(
                    color: color.surfaceContainer,
                    borderRadius: BorderRadius.circular(26),
                    border: Border.all(
                      color: color.outlineVariant.withValues(alpha: .6),
                    ),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: SingleChildScrollView(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (app.draftAttachments.isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 4),
                                  child: DraftAttachmentStrip(
                                    key: const ValueKey('draft-attachments'),
                                    attachments: app.draftAttachments,
                                    services: app.services,
                                    enabled: !app.busy,
                                    onRemove: app.removeAttachment,
                                    onPreview: (image) => _image(image.path),
                                  ),
                                ),
                              TextField(
                                key: const ValueKey('composer-text'),
                                controller: _composer,
                                focusNode: _focus,
                                minLines: 1,
                                maxLines: 6,
                                enabled: app.providers.isNotEmpty,
                                keyboardType: TextInputType.multiline,
                                style: Theme.of(
                                  context,
                                ).textTheme.bodyLarge?.copyWith(height: 1.4),
                                contentInsertionConfiguration:
                                    app.canInsertKeyboardImage
                                    ? ContentInsertionConfiguration(
                                        allowedMimeTypes: const [
                                          'image/png',
                                          'image/jpeg',
                                          'image/gif',
                                          'image/webp',
                                        ],
                                        onContentInserted: _insertKeyboardImage,
                                      )
                                    : null,
                                decoration: InputDecoration(
                                  hintText: l.messageHint,
                                  isDense: true,
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 10,
                                  ),
                                  border: InputBorder.none,
                                  enabledBorder: InputBorder.none,
                                  focusedBorder: InputBorder.none,
                                  disabledBorder: InputBorder.none,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      Row(
                        key: const ValueKey('composer-actions'),
                        children: [
                          _attachmentMenu(app, l),
                          const Spacer(),
                          if (app.busy || app.remoteRunning)
                            IconButton.filled(
                              key: const ValueKey('composer-stop'),
                              tooltip: l.stop,
                              onPressed: app.stop,
                              icon: const Icon(Icons.stop_rounded),
                            )
                          else
                            ValueListenableBuilder<TextEditingValue>(
                              valueListenable: _composer,
                              builder: (context, value, child) =>
                                  IconButton.filled(
                                    tooltip: l.send,
                                    onPressed:
                                        app.selectedProvider == null ||
                                            (value.text.trim().isEmpty &&
                                                app.draftAttachments.isEmpty)
                                        ? null
                                        : _send,
                                    icon: const Icon(
                                      Icons.arrow_upward_rounded,
                                    ),
                                  ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _send() {
    final app = ref.read(appControllerProvider);
    final value = _composer.text;
    if (value.trim().isEmpty &&
        ref.read(appControllerProvider).draftAttachments.isEmpty) {
      return;
    }
    _composer.clear();
    _focus.requestFocus();
    final userIds = {
      for (final message in app.messages)
        if (message.role == MessageRole.user) message.id,
    };
    _run(() async {
      await app.send(value);
      if (mounted &&
          app.errorCode != null &&
          _composer.text.isEmpty &&
          !app.messages.any(
            (m) => m.role == MessageRole.user && !userIds.contains(m.id),
          )) {
        _composer.text = value;
      }
    });
  }

  Future<bool> _confirm(String title, String body, String action) async {
    final l = AppLocalizations.of(context);
    return await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(title),
            content: Text(body),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text(l.cancel),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(action),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<String?> _editText(
    String title,
    String initial, {
    bool multiline = true,
  }) async {
    final l = AppLocalizations.of(context);
    final controller = TextEditingController(text: initial);
    final value = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: SizedBox(
          width: 560,
          child: TextField(
            controller: controller,
            autofocus: true,
            minLines: multiline ? 3 : 1,
            maxLines: multiline ? 10 : 1,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: Text(l.save),
          ),
        ],
      ),
    );
    // The dialog's closing animation can still reference its controller.
    await Future<void>.delayed(const Duration(milliseconds: 250));
    controller.dispose();
    return value;
  }

  Future<void> _chooseProvider() async {
    final app = ref.read(appControllerProvider);
    final l = AppLocalizations.of(context);
    if (app.providers.isEmpty) {
      await Navigator.push<void>(
        context,
        MaterialPageRoute(builder: (_) => const ProviderEditor()),
      );
      return;
    }
    unawaited(app.refreshProviderModels());
    var modelQuery = '';
    final id = await showModalBottomSheet<(String, String)>(
      context: context,
      showDragHandle: true,
      builder: (context) => StatefulBuilder(
        builder: (context, updatePicker) => AnimatedBuilder(
          animation: app,
          builder: (context, _) => SafeArea(
            child: ListView(
              shrinkWrap: true,
              children: [
                Padding(
                  padding: const EdgeInsets.all(20),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          l.chooseModel,
                          style: Theme.of(context).textTheme.titleLarge,
                        ),
                      ),
                      if (app.fetchingModels)
                        Text(
                          '${l.loadModels}…',
                          style: Theme.of(context).textTheme.labelSmall,
                        )
                      else
                        IconButton(
                          tooltip: l.loadModels,
                          icon: const Icon(Icons.refresh),
                          onPressed: () =>
                              app.refreshProviderModels(force: true),
                        ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                  child: TextField(
                    key: const ValueKey('main-model-search'),
                    decoration: InputDecoration(
                      labelText: l.model,
                      prefixIcon: const Icon(Icons.search),
                    ),
                    onChanged: (value) => updatePicker(
                      () => modelQuery = value.trim().toLowerCase(),
                    ),
                  ),
                ),
                if (app.modelFetchErrors.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 8,
                    ),
                    child: Text(
                      l.connectionFailed,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                for (final p in app.providers)
                  for (final model in p.models)
                    if (modelQuery.isEmpty ||
                        '${model.id} ${model.displayName} ${p.displayName}'
                            .toLowerCase()
                            .contains(modelQuery))
                      ListTile(
                        leading: Icon(
                          p.forModel(model.id).generatesImages
                              ? Icons.image_outlined
                              : providerIcon(p),
                        ),
                        title: Text(model.displayName),
                        subtitle: app.providers.length > 1
                            ? Text(p.displayName)
                            : null,
                        trailing:
                            p.id == app.selectedProvider?.id &&
                                model.id == app.selectedProvider?.model
                            ? const Icon(Icons.check)
                            : null,
                        onTap: () => Navigator.pop(context, (p.id, model.id)),
                      ),
              ],
            ),
          ),
        ),
      ),
    );
    if (id == null ||
        !mounted ||
        id.$1 == app.selectedProvider?.id &&
            id.$2 == app.selectedProvider?.model) {
      return;
    }
    if (app.conversation != null &&
        id.$1 != app.selectedProvider?.id &&
        !await _confirm(
          l.changeProvider,
          l.changeProviderBody,
          l.continueAction,
        )) {
      return;
    }
    await _run(() => app.selectProvider(id.$1, model: id.$2));
  }

  Future<void> _copy(String value) async {
    await ref.read(appControllerProvider).services.copyText(value);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(AppLocalizations.of(context).copied),
          duration: const Duration(seconds: 1),
        ),
      );
    }
  }

  String _plainText(String value) => md.Document(
    extensionSet: md.ExtensionSet.gitHubFlavored,
  ).parseLines(value.split('\n')).map((node) => node.textContent).join('\n');

  Future<void> _messageActions(ChatMessage message) async {
    final app = ref.read(appControllerProvider);
    final l = AppLocalizations.of(context);
    // A message the Den is still sending can be copied, not changed.
    final editable =
        !app.busy &&
        !app.remoteRunning &&
        app.tree.messageById(message.id) != null;
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final item in <(String, IconData, String)>[
                ('copy', Icons.copy_outlined, l.copy),
                ('markdown', Icons.code, l.copyMarkdown),
                ('select', Icons.text_fields, l.selectText),
                ('share', Icons.ios_share, l.share),
                if (editable && message.role == MessageRole.user)
                  ('edit', Icons.edit_outlined, l.edit),
                if (editable && message.role == MessageRole.assistant)
                  ('regenerate', Icons.refresh, l.regenerate),
                if (editable) ('rewind', Icons.history, l.rewind),
                if (editable)
                  ('deleteAfter', Icons.delete_sweep_outlined, l.rewindDelete),
                if (message.contextEnvelope != null)
                  ('context', Icons.data_object, l.developerContext),
              ])
                ListTile(
                  leading: Icon(item.$2),
                  title: Text(item.$3),
                  onTap: () => Navigator.pop(context, item.$1),
                ),
            ],
          ),
        ),
      ),
    );
    if (action == null || !mounted) return;
    switch (action) {
      case 'copy':
        await _run(() => _copy(_plainText(message.text)));
      case 'markdown':
        await _run(() => _copy(message.text));
      case 'share':
        await _run(() => app.services.shareText(message.text));
      case 'select':
        await showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(l.selectText),
            content: SingleChildScrollView(child: SelectableText(message.text)),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text(l.close),
              ),
            ],
          ),
        );
      case 'context':
        await showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(l.developerContext),
            content: SelectableText(message.contextEnvelope!),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text(l.close),
              ),
            ],
          ),
        );
      case 'edit':
        final text = await _editText(l.edit, message.text);
        if (text != null && text.trim().isNotEmpty) {
          await _run(() => app.send(text, editing: message));
        }
      case 'regenerate':
        await _run(() => app.regenerate(message));
      case 'rewind':
        await _rewind(message);
      case 'deleteAfter':
        if (await _confirm(l.rewindDelete, l.rewindDeleteBody, l.delete)) {
          await _rewind(message, deleteAfter: true);
        }
    }
  }

  Future<void> _rewind(ChatMessage message, {bool deleteAfter = false}) async {
    final app = ref.read(appControllerProvider);
    final l = AppLocalizations.of(context);
    final effects = app.sideEffectsAfter(message);
    if (effects.isNotEmpty) {
      final choice = await showModalBottomSheet<String>(
        context: context,
        showDragHandle: true,
        isScrollControlled: true,
        builder: (context) => SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * .7,
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l.sideEffectsTitle,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  const SizedBox(height: 12),
                  Text(l.sideEffectsBody),
                  for (final effect in effects)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(effect.summary),
                      subtitle: Text(
                        effect.memoryUndo != null
                            ? l.memorySaved
                            : effect.backupPath ?? l.noBackup,
                      ),
                    ),
                  Wrap(
                    spacing: 8,
                    children: [
                      TextButton(
                        onPressed: () => Navigator.pop(context),
                        child: Text(l.cancel),
                      ),
                      OutlinedButton(
                        onPressed: () => Navigator.pop(context, 'rewind'),
                        child: Text(l.rewindOnly),
                      ),
                      if (effects.any(
                        (e) => e.backupPath != null || e.memoryUndo != null,
                      ))
                        FilledButton(
                          onPressed: () => Navigator.pop(context, 'restore'),
                          child: Text(l.restoreAndRewind),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      if (choice == null) return;
      if (choice == 'restore') {
        try {
          await app.restoreSideEffects(effects);
        } catch (_) {
          if (mounted) {
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(SnackBar(content: Text(l.restoreFailed)));
          }
          return;
        }
      }
    }
    await _run(() => app.rewind(message, deleteAfter: deleteAfter));
  }

  Future<void> _image(String source) async {
    final l = AppLocalizations.of(context);
    final services = ref.read(appControllerProvider).services;
    final uri = Uri.tryParse(source);
    if (uri?.scheme == 'https') {
      await _run(() => services.openLink(uri!));
      return;
    }
    await _run(() async {
      final bytes = await services.readWorkspaceImage(source);
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (context) => Dialog.fullscreen(
          child: Scaffold(
            appBar: AppBar(
              title: Text(l.image),
              actions: [
                IconButton(
                  tooltip: l.imageReferenceInput,
                  onPressed: ref.read(appControllerProvider).busy
                      ? null
                      : () => _run(() async {
                          await ref
                              .read(appControllerProvider)
                              .attachWorkspaceImage(source);
                          if (context.mounted) Navigator.pop(context);
                        }),
                  icon: const Icon(Icons.add_photo_alternate_outlined),
                ),
                IconButton(
                  tooltip: l.share,
                  onPressed: () =>
                      _run(() => services.shareWorkspaceFile(source)),
                  icon: const Icon(Icons.ios_share),
                ),
              ],
            ),
            body: Center(
              child: InteractiveViewer(
                minScale: .5,
                maxScale: 5,
                child: Image.memory(
                  bytes,
                  errorBuilder: (_, error, stack) => Text(l.fileUnavailable),
                ),
              ),
            ),
          ),
        ),
      );
    }, failure: l.fileUnavailable);
  }

  String _error(String? code, AppLocalizations l) => switch (code) {
    'contextTooLarge' => l.contextTooLarge,
    'contextCompactionFailed' => l.contextCompactionFailed,
    'contextCompactionDisabled' => l.contextCompactionDisabled,
    'contextCompactionInterrupted' => l.contextCompactionInterrupted,
    'contextCompactionTimeout' => l.contextCompactionTimeout,
    'visionRequired' => l.visionRequired,
    'imageReferenceLimit' => l.imageReferenceLimit,
    'attachmentLimit' => l.attachmentLimit,
    'imageUnavailable' => l.imageUnavailable,
    'unsupportedImage' => l.unsupportedImage,
    'toolStepLimit' => l.toolStepLimit,
    'toolLoopDetected' => l.toolLoopDetected,
    'localModelMissing' => l.localModelMissing,
    'localModelLoad' => l.localModelLoad,
    'aicoreUnavailable' => l.aicoreUnavailable,
    'aicoreUpdate' => l.aicoreUpdate,
    'aicoreRequestTooLarge' => l.aicoreRequestTooLarge,
    'aicoreBusy' => l.aicoreBusy,
    'aicoreFailed' => l.aicoreFailed,
    'aicoreHelp' => l.aicoreHelp,
    'aicoreToolsUnavailable' => l.aicoreToolsUnavailable,
    'aicoreInvalidTools' => l.aicoreInvalidTools,
    'aicoreBackground' => l.aicoreBackground,
    'appleUnavailable' => l.appleUnavailable,
    'appleUpdate' => l.appleUpdate,
    'appleDisabled' => l.appleDisabled,
    'appleNotReady' => l.appleNotReady,
    'appleRequestTooLarge' => l.appleRequestTooLarge,
    'appleBusy' => l.appleBusy,
    'appleBackground' => l.appleBackground,
    'appleGuardrail' => l.appleGuardrail,
    'appleLanguage' => l.appleLanguage,
    'appleImageInput' => l.appleImageInput,
    'appleFailed' => l.appleFailed,
    'modelErrorNoSpace' => l.modelErrorNoSpace,
    'noProviderSelected' => l.noProviderSelected,
    'providerRemoved' => l.providerRemoved,
    'emptyResponse' => l.emptyResponse,
    'toolsLater' => l.toolsLater,
    'operationFailed' => l.operationFailed,
    'denRunFailed' => l.denRunFailed,
    _ => code ?? l.operationFailed,
  };

  Widget _history(
    AppController app,
    AppLocalizations l, {
    bool drawer = false,
  }) => SafeArea(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 20, 20, 18),
          child: Row(
            children: [
              TakoMark(color: Theme.of(context).colorScheme.primary),
              const SizedBox(width: 10),
              Text(kAppName, style: Theme.of(context).textTheme.titleLarge),
              const Spacer(),
              if (drawer)
                IconButton(
                  tooltip: l.close,
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: FilledButton.tonalIcon(
            onPressed: app.busy
                ? null
                : () async {
                    if (drawer) Navigator.pop(context);
                    await _run(app.newChat);
                  },
            icon: const Icon(Icons.add),
            label: Text(l.newChat),
          ),
        ),
        const SizedBox(height: 24),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Text(l.chats, style: Theme.of(context).textTheme.labelLarge),
        ),
        const SizedBox(height: 8),
        Expanded(
          child: app.conversations.isEmpty
              ? Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    l.noChats,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                )
              : ListView(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  children: [
                    for (final chat in app.conversations)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: ListTile(
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                          selected: chat.id == app.conversation?.id,
                          selectedTileColor: Theme.of(
                            context,
                          ).colorScheme.secondaryContainer,
                          title: Text(
                            chat.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: app.den.runningIn(chat.id)
                              ? Row(
                                  key: ValueKey('den-running-${chat.id}'),
                                  children: [
                                    const SizedBox(
                                      width: 10,
                                      height: 10,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 1.5,
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Flexible(
                                      child: Text(
                                        l.denRunInList,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  ],
                                )
                              : Text(
                                  DateFormat.MMMd(
                                    l.localeName,
                                  ).format(chat.updatedAt.toLocal()),
                                ),
                          onTap: app.busy
                              ? null
                              : () async {
                                  if (drawer) Navigator.pop(context);
                                  await _run(
                                    () => app.openConversation(chat.id),
                                  );
                                },
                          trailing: IconButton(
                            tooltip: l.delete,
                            icon: const Icon(Icons.delete_outline, size: 18),
                            onPressed: app.busy
                                ? null
                                : () async {
                                    if (await _confirm(
                                      l.delete,
                                      l.deleteChatBody,
                                      l.delete,
                                    )) {
                                      await _run(
                                        () => app.deleteConversation(chat.id),
                                      );
                                    }
                                  },
                          ),
                        ),
                      ),
                  ],
                ),
        ),
        const Divider(height: 1),
        ListTile(
          leading: const Icon(Icons.settings_outlined),
          title: Text(l.settings),
          onTap: () async {
            if (drawer) Navigator.pop(context);
            await Navigator.push<void>(
              context,
              MaterialPageRoute(builder: (_) => const SettingsScreen()),
            );
          },
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 20),
          child: Row(
            children: [
              const Icon(Icons.lock_outline, size: 13),
              const SizedBox(width: 6),
              Text(l.privacy, style: Theme.of(context).textTheme.labelSmall),
            ],
          ),
        ),
      ],
    ),
  );

  void _openToolAttachment(ContentBlock block) {
    if (block is ImageBlock) {
      _image(block.path);
    } else if (block is FileBlock) {
      _run(
        () => ref
            .read(appControllerProvider)
            .services
            .shareWorkspaceFile(block.path),
        failure: AppLocalizations.of(context).fileUnavailable,
      );
    }
  }

  VisualLabels _visualLabels(AppLocalizations l) => VisualLabels(
    localeName: l.localeName,
    drawing: l.visualDrawing,
    failed: l.visualFailed,
    showTable: l.visualShowTable,
    showChart: l.visualShowChart,
    showCode: l.visualShowCode,
    showDiagram: l.visualShowDiagram,
    fullScreen: l.visualFullScreen,
    shareImage: l.visualShareImage,
    other: l.visualOther,
    total: l.visualTotal,
    sourcePrefix: l.visualSourcePrefix,
    chart: l.visualChart,
    flowchart: l.visualFlowchart,
    sequence: l.visualSequence,
    mindmap: l.visualMindmap,
    timeline: l.visualTimeline,
    gantt: l.visualGantt,
    done: l.timelineDone,
    inProgress: l.timelineInProgress,
    upcoming: l.timelineUpcoming,
    critical: l.ganttCritical,
    milestone: l.ganttMilestone,
    note: l.calloutNote,
    tip: l.calloutTip,
    important: l.calloutImportant,
    warning: l.calloutWarning,
    caution: l.calloutCaution,
    details: l.detailsSummary,
    spoiler: l.spoilerHidden,
    footnote: l.footnoteLabel,
    loadImage: l.loadImage,
    loadPreview: l.loadPreview,
    loadMap: l.loadMap,
    loadFailed: l.loadFailed,
  );

  /// Whether [url] reached the chat before a reply used it: in the user's
  /// own messages or in tool results, not only in what a model wrote.
  bool _seenUrl(AppController app, String url) => app.messages.any(
    (message) =>
        message.role != MessageRole.assistant &&
        message.content.any(
          (block) => switch (block) {
            TextBlock(:final text) => text.contains(url),
            ToolResultBlock(:final content) => content.contains(url),
            _ => false,
          },
        ),
  );

  Widget _messageContent(
    ChatMessage message,
    List<ContentBlock> blocks,
    AppController app,
    AppLocalizations l, {
    required String identity,
    List<ImageBlock> generated = const [],
  }) {
    final children = <Widget>[];
    final thinking = blocks
        .whereType<ReasoningBlock>()
        .map((b) => b.text)
        .join('\n');
    if (thinking.isNotEmpty) {
      children.add(
        ThinkingSection(
          key: ValueKey('thinking-$identity'),
          text: thinking,
          label: l.thinking,
          hasAnswer: blocks.whereType<TextBlock>().any(
            (b) => b.text.isNotEmpty,
          ),
        ),
      );
    }
    var text = '';
    var part = 0;
    void flushText() {
      if (text.isEmpty) return;
      children.add(
        MessageMarkdown(
          key: ValueKey('message-text-$identity-${part++}'),
          data: text,
          isStreaming: message.status == MessageStatus.streaming,
          // Mermaid pasted by the user stays the text they wrote.
          visuals: message.role != MessageRole.user,
          copyLabel: l.copy,
          imageLabel: l.image,
          fileLabel: l.file,
          visualLabels: _visualLabels(l),
          onCopy: (value) => _run(() => _copy(value)),
          onShareImage: (image) => _run(
            () async => app.services.shareImageFile(
              image.fileName,
              await image.toPng(),
            ),
            failure: l.visualShareFailed,
          ),
          onLink: (uri) => _openLink(app, uri),
          onReply:
              message.role == MessageRole.assistant &&
                  message.id == _latestId &&
                  message.status == MessageStatus.done &&
                  !app.busy &&
                  !app.remoteRunning
              ? (text) => _run(() => app.send(text))
              : null,
          web: WebEmbeds(
            preview: app.webPreviews.preview,
            image: app.webPreviews.image,
            tile: app.webPreviews.tile,
            autoLoad: app.browserSettings.loadWebContent,
            trusted: (url) => _seenUrl(app, url),
            loaded: app.webPreviews.loaded,
          ),
          onFile: (path) => _run(
            () => app.services.shareWorkspaceFile(path),
            failure: l.fileUnavailable,
          ),
          onImage: _image,
          imageBuilder: generated.isEmpty
              ? null
              : (context, source, _) {
                  final image = placedGeneratedImage(source, generated);
                  return image == null
                      ? null
                      : MessageImage(
                          image: image,
                          services: app.services,
                          onOpen: () => _image(image.path),
                        );
                },
        ),
      );
      text = '';
    }

    for (final block in blocks) {
      if (block is TextBlock) {
        text += block.text;
      } else if (block is ImageBlock) {
        flushText();
        children.add(
          message.role != MessageRole.user && !block.path.startsWith('https:')
              ? MessageImage(
                  key: ValueKey('message-image-${block.path}'),
                  image: block,
                  services: app.services,
                  onOpen: () => _image(block.path),
                )
              : ActionChip(
                  avatar: const Icon(Icons.image_outlined),
                  label: Text(block.alt ?? l.image),
                  onPressed: () => _image(block.path),
                ),
        );
      } else if (block is FileBlock) {
        flushText();
        children.add(
          ActionChip(
            avatar: const Icon(Icons.description_outlined),
            label: Text(block.name),
            onPressed: () => _run(
              () => app.services.shareWorkspaceFile(block.path),
              failure: l.fileUnavailable,
            ),
          ),
        );
      }
    }
    flushText();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
  }

  OnDeviceCapability get _onDevice =>
      ref.read(appControllerProvider).services.onDevice;

  Widget _messageState(
    ChatMessage message,
    AppLocalizations l, {
    bool showStreaming = true,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [
      if (showStreaming && message.status == MessageStatus.streaming)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 8),
              ListenableBuilder(
                listenable: _onDevice,
                builder: (context, _) => Text(
                  _onDevice.loadingModel == null ? l.streaming : l.loadingModel,
                  style: Theme.of(context).textTheme.labelSmall,
                ),
              ),
            ],
          ),
        ),
      if (message.status == MessageStatus.stopped)
        Text(
          l.stopped,
          style: TextStyle(color: Theme.of(context).colorScheme.outline),
        ),
      if (message.status == MessageStatus.error)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            _error(message.error, l),
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ),
    ],
  );

  Widget _messageMetadata(
    ChatMessage message,
    AppController app,
    AppLocalizations l,
  ) {
    final color = Theme.of(context).colorScheme;
    final siblings = _siblings(app, message.id);
    final branch = siblings.indexWhere((m) => m.id == message.id);
    final locked = app.busy || app.remoteRunning;
    return Wrap(
      key: ValueKey('message-metadata-${message.id}'),
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          DateFormat.Hm(l.localeName).format(message.wallTime),
          style: Theme.of(
            context,
          ).textTheme.labelSmall?.copyWith(color: color.outline),
        ),
        const SizedBox(width: 8),
        if (siblings.length > 1) ...[
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: l.previousBranch,
            icon: const Icon(Icons.chevron_left, size: 18),
            onPressed: locked || branch <= 0
                ? null
                : () => _run(() => app.switchBranch(siblings[branch - 1])),
          ),
          Text(
            '${branch + 1}/${siblings.length}',
            style: Theme.of(context).textTheme.labelSmall,
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: l.nextBranch,
            icon: const Icon(Icons.chevron_right, size: 18),
            onPressed: locked || branch >= siblings.length - 1
                ? null
                : () => _run(() => app.switchBranch(siblings[branch + 1])),
          ),
        ],
        if (message.status == MessageStatus.error ||
            message.status == MessageStatus.stopped)
          TextButton.icon(
            onPressed: locked
                ? null
                : () => _run(() => app.retryResponse(message)),
            icon: const Icon(Icons.refresh, size: 16),
            label: Text(l.retry),
          ),
        IconButton(
          visualDensity: VisualDensity.compact,
          tooltip: l.messageActions,
          icon: const Icon(Icons.more_horiz, size: 18),
          onPressed: () => _messageActions(message),
        ),
      ],
    );
  }

  Widget _message(ChatMessage message, AppController app, AppLocalizations l) {
    final color = Theme.of(context).colorScheme;
    return RepaintBoundary(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
        child: Align(
          alignment: Alignment.centerRight,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 600),
            child: GestureDetector(
              onLongPress: () => _messageActions(message),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Container(
                    key: ValueKey('message-bubble-${message.id}'),
                    padding: const EdgeInsets.fromLTRB(18, 14, 14, 10),
                    decoration: BoxDecoration(
                      color: color.secondaryContainer.withValues(alpha: .65),
                      borderRadius: BorderRadius.circular(22),
                    ),
                    child: _messageContent(
                      message,
                      message.content,
                      app,
                      l,
                      identity: message.id,
                    ),
                  ),
                  _messageState(message, l),
                  _messageMetadata(message, app, l),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _timelineAssistant(
    ChatTimelineEntry entry,
    AppController app,
    AppLocalizations l,
  ) {
    final last = entry.messages.last;
    if (last.status != MessageStatus.streaming) {
      return _assistantTurn(entry, app, l);
    }
    return ValueListenableBuilder<ChatMessage?>(
      valueListenable: app.liveResponse,
      builder: (context, live, _) =>
          _assistantTurn(entry.withLiveResponse(live), app, l),
    );
  }

  Widget _assistantTurn(
    ChatTimelineEntry entry,
    AppController app,
    AppLocalizations l,
  ) {
    final last = entry.lastAssistant!;
    final segments = buildAssistantSegments(entry.messages);
    final generated = generatedImages(entry.messages);
    final color = Theme.of(context).colorScheme;
    return RepaintBoundary(
      key: ValueKey('assistant-turn-${entry.anchor.id}'),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
        child: Align(
          alignment: Alignment.centerLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: GestureDetector(
              onLongPress: () => _messageActions(last),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    key: ValueKey('message-bubble-${entry.anchor.id}'),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          key: ValueKey(
                            'assistant-turn-header-${entry.anchor.id}',
                          ),
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Row(
                            children: [
                              TakoMark(size: 19, color: color.primary),
                              const SizedBox(width: 8),
                              Text(
                                kAppName,
                                style: Theme.of(context).textTheme.labelLarge,
                              ),
                            ],
                          ),
                        ),
                        for (final (index, segment) in segments.indexed)
                          switch (segment) {
                            AssistantContentSegment() => Padding(
                              padding: EdgeInsets.only(
                                top: index == 0 || segment.blocks.isEmpty
                                    ? 0
                                    : 8,
                              ),
                              child: GestureDetector(
                                onLongPress: () =>
                                    _messageActions(segment.message),
                                child: _messageContent(
                                  segment.message,
                                  segment.blocks,
                                  app,
                                  l,
                                  identity: '${segment.message.id}:$index',
                                  generated: generated,
                                ),
                              ),
                            ),
                            ToolRunSegment() => Padding(
                              padding: EdgeInsets.only(
                                top: index == 0 ? 0 : 4,
                                bottom: 2,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  ToolRunSummary(
                                    app: app,
                                    run: segment,
                                    onAttachment: _openToolAttachment,
                                    onMessageActions: _messageActions,
                                  ),
                                  MemorySavedChips(app: app, run: segment),
                                ],
                              ),
                            ),
                          },
                      ],
                    ),
                  ),
                  _messageState(
                    last,
                    l,
                    showStreaming: !last.content.any(
                      (block) => block is ToolCallBlock,
                    ),
                  ),
                  // Earlier branch points remain reachable without duplicating
                  // every intermediate timestamp, action row and assistant header.
                  for (final message in entry.messages)
                    if (message.role == MessageRole.assistant &&
                        message.id != last.id &&
                        _siblings(app, message.id).length > 1)
                      _intermediateBranch(message, app, l),
                  KeyedSubtree(
                    key: ValueKey('assistant-turn-metadata-${entry.anchor.id}'),
                    child: _messageMetadata(last, app, l),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// A message's branches; none for one the Den has not synced yet.
  List<ChatMessage> _siblings(AppController app, String id) =>
      app.tree.messageById(id) == null ? const [] : app.tree.siblingsOf(id);

  Widget _intermediateBranch(
    ChatMessage message,
    AppController app,
    AppLocalizations l,
  ) {
    final siblings = _siblings(app, message.id);
    final branch = siblings.indexWhere((m) => m.id == message.id);
    final locked = app.busy || app.remoteRunning;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          visualDensity: VisualDensity.compact,
          tooltip: l.previousBranch,
          icon: const Icon(Icons.chevron_left, size: 18),
          onPressed: locked || branch <= 0
              ? null
              : () => _run(() => app.switchBranch(siblings[branch - 1])),
        ),
        Text(
          '${branch + 1}/${siblings.length}',
          style: Theme.of(context).textTheme.labelSmall,
        ),
        IconButton(
          visualDensity: VisualDensity.compact,
          tooltip: l.nextBranch,
          icon: const Icon(Icons.chevron_right, size: 18),
          onPressed: locked || branch >= siblings.length - 1
              ? null
              : () => _run(() => app.switchBranch(siblings[branch + 1])),
        ),
      ],
    );
  }

  /// What the Den is doing while no reply text is streaming: waiting in its
  /// queue, or preparing the next step.
  Widget _remoteStatus(AppController app, AppLocalizations l) {
    final reply = app.remoteReply;
    final theme = Theme.of(context);
    return Padding(
      key: const ValueKey('den-run-status'),
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
      child: Row(
        children: [
          const SizedBox(
            width: 12,
            height: 12,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              reply?.queued ?? false ? l.denRunQueued : l.denRunWorking,
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.outline,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(appControllerProvider.select((value) => value.pendingApproval), (
      _,
      request,
    ) {
      if (request != null) _focus.unfocus();
    });
    final app = ref.watch(appControllerProvider);
    final l = AppLocalizations.of(context);
    final openRun = app.automation.pendingOpenRunId;
    if (openRun != null) {
      app.automation.pendingOpenRunId = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          Navigator.push<void>(
            context,
            MaterialPageRoute(
              builder: (_) => AutomationRunScreen(runId: openRun),
            ),
          );
        }
      });
    }
    final visible = app.visibleMessages;
    final previousLeaf = _latestId;
    _latestId = visible.lastOrNull?.id;
    if (previousLeaf != null &&
        previousLeaf != _latestId &&
        !identical(_timelinePath, visible) &&
        !visible.any((message) => message.id == previousLeaf)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _scroll.hasClients) _scroll.jumpTo(0);
      });
    }
    if (!identical(_timelinePath, visible)) {
      _timelinePath = visible;
      _timeline = buildChatTimeline(visible);
      _timelineIndices = {
        for (var index = 0; index < _timeline.length; index++)
          _timeline[index].anchor.id: _timeline.length - 1 - index,
      };
    }
    final timeline = _timeline;
    final wide = MediaQuery.sizeOf(context).width >= 1000;
    // While the Den answers, the end of the branch is still growing.
    final continuations = visible.isEmpty || app.remoteRunning
        ? const <ChatMessage>[]
        : app.tree.childrenOf(visible.last.id);
    final remoteStatus =
        app.remoteRunning &&
        visible.lastOrNull?.status != MessageStatus.streaming &&
        app.remoteReply?.activity != 'tool';
    final continuationRows = continuations.isEmpty && !remoteStatus ? 0 : 1;
    return Scaffold(
      drawer: wide ? null : Drawer(child: _history(app, l, drawer: true)),
      body: Row(
        children: [
          if (wide)
            SizedBox(
              width: 282,
              child: ColoredBox(
                color: Theme.of(context).colorScheme.surfaceContainerLow,
                child: _history(app, l),
              ),
            ),
          Expanded(
            child: Column(
              children: [
                AppBar(
                  automaticallyImplyLeading: !wide,
                  title: InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: app.busy ? null : _chooseProvider,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  app.selectedProvider?.modelDisplayName ??
                                      kAppName,
                                  style: Theme.of(
                                    context,
                                  ).textTheme.titleMedium,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                if (app.providers.length > 1 ||
                                    app.selectedProvider == null)
                                  Text(
                                    app.selectedProvider?.displayName ??
                                        l.chooseModel,
                                    style: Theme.of(
                                      context,
                                    ).textTheme.labelSmall,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          const Icon(Icons.expand_more, size: 20),
                        ],
                      ),
                    ),
                  ),
                  actions: [
                    if (app.services.browser.isAvailable)
                      IconButton(
                        key: const ValueKey('open-browser'),
                        tooltip: l.openBrowser,
                        onPressed: () =>
                            _run(() => openBrowserScreen(context, app)),
                        icon: const Icon(Icons.public),
                      ),
                    if (app.conversation == null)
                      IconButton(
                        key: const ValueKey('incognito-toggle'),
                        tooltip: l.incognitoChat,
                        isSelected: app.incognitoDraft,
                        onPressed: app.busy
                            ? null
                            : () => _run(
                                () =>
                                    app.newChat(incognito: !app.incognitoDraft),
                              ),
                        icon: const Icon(Icons.visibility_off_outlined),
                        selectedIcon: const Icon(Icons.visibility_off),
                      ),
                    if (app.conversation != null && !app.incognito)
                      IconButton(
                        tooltip: l.renameChat,
                        onPressed: app.busy
                            ? null
                            : () async {
                                final title = await _editText(
                                  l.renameChat,
                                  app.conversation!.title,
                                  multiline: false,
                                );
                                if (title != null) {
                                  await _run(
                                    () => app.renameConversation(title),
                                  );
                                }
                              },
                        icon: const Icon(Icons.edit_outlined, size: 20),
                      ),
                    IconButton(
                      tooltip: l.newChat,
                      onPressed: app.busy ? null : () => _run(app.newChat),
                      icon: const Icon(Icons.add_comment_outlined),
                    ),
                    const SizedBox(width: 8),
                  ],
                ),
                if (app.incognito && visible.isNotEmpty)
                  Material(
                    key: const ValueKey('incognito-banner'),
                    color: Theme.of(context).colorScheme.secondaryContainer,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 20,
                        vertical: 8,
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.visibility_off_outlined, size: 18),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              '${l.incognitoChat} · ${l.incognitoBody}',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                Expanded(
                  child: GestureDetector(
                    key: const ValueKey('chat-history-surface'),
                    behavior: HitTestBehavior.translucent,
                    onTap: _focus.unfocus,
                    child: visible.isEmpty
                        ? Center(
                            child: SingleChildScrollView(
                              padding: const EdgeInsets.all(32),
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(
                                  maxWidth: 420,
                                ),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.all(20),
                                      decoration: BoxDecoration(
                                        color: Theme.of(
                                          context,
                                        ).colorScheme.secondaryContainer,
                                        shape: BoxShape.circle,
                                      ),
                                      child: IconTheme.merge(
                                        data: IconThemeData(
                                          size: 44,
                                          color: Theme.of(
                                            context,
                                          ).colorScheme.primary,
                                        ),
                                        child: app.incognito
                                            ? const Icon(
                                                Icons.visibility_off_outlined,
                                              )
                                            : const TakoMark(),
                                      ),
                                    ),
                                    const SizedBox(height: 28),
                                    Text(
                                      app.providers.isEmpty
                                          ? l.noProviders
                                          : app.incognito
                                          ? l.incognitoChat
                                          : l.welcome,
                                      textAlign: TextAlign.center,
                                      style: Theme.of(
                                        context,
                                      ).textTheme.headlineSmall,
                                    ),
                                    const SizedBox(height: 14),
                                    Text(
                                      app.providers.isEmpty
                                          ? l.setupBody
                                          : app.incognito
                                          ? l.incognitoBody
                                          : app.den.account != null
                                          ? l.denWelcomeBody(
                                              app.den.account!.serverName,
                                            )
                                          : l.welcomeBody,
                                      textAlign: TextAlign.center,
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodyLarge
                                          ?.copyWith(height: 1.65),
                                    ),
                                    if (app.providers.isEmpty)
                                      Padding(
                                        padding: const EdgeInsets.only(top: 24),
                                        child: FilledButton.icon(
                                          onPressed: () => Navigator.push<void>(
                                            context,
                                            MaterialPageRoute(
                                              builder: (_) =>
                                                  const ProviderEditor(),
                                            ),
                                          ),
                                          icon: const Icon(Icons.add),
                                          label: Text(l.addProvider),
                                        ),
                                      ),
                                    if (app.providers.isEmpty &&
                                        app.services.onDevice.isAvailable)
                                      Padding(
                                        padding: const EdgeInsets.only(top: 8),
                                        child: TextButton.icon(
                                          key: const ValueKey(
                                            'setup-on-device',
                                          ),
                                          onPressed: () => Navigator.push<void>(
                                            context,
                                            MaterialPageRoute(
                                              builder: (_) =>
                                                  const OnDeviceModelsScreen(),
                                            ),
                                          ),
                                          icon: const Icon(
                                            Icons.smartphone_outlined,
                                          ),
                                          label: Text(l.useOnDeviceModel),
                                        ),
                                      ),
                                    if (app.providers.isEmpty)
                                      Padding(
                                        padding: const EdgeInsets.only(top: 8),
                                        child: TextButton.icon(
                                          key: const ValueKey('setup-den'),
                                          onPressed: () => Navigator.push<void>(
                                            context,
                                            MaterialPageRoute(
                                              builder: (_) =>
                                                  const DenConnectScreen(),
                                            ),
                                          ),
                                          icon: const Icon(
                                            Icons.cottage_outlined,
                                          ),
                                          label: Text(l.denConnectEntry),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          )
                        : Align(
                            alignment: Alignment.topCenter,
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 840),
                              child: ListView.builder(
                                key: const ValueKey('chat-history-list'),
                                keyboardDismissBehavior:
                                    ScrollViewKeyboardDismissBehavior.onDrag,
                                controller: _scroll,
                                reverse: true,
                                findChildIndexCallback: (key) {
                                  if (key ==
                                          const ValueKey(
                                            'chat-continuations',
                                          ) ||
                                      key == const ValueKey('den-run-status')) {
                                    return continuationRows == 0 ? null : 0;
                                  }
                                  if (key is! ValueKey<String>) return null;
                                  final index = _timelineIndices[key.value];
                                  return index == null
                                      ? null
                                      : index + continuationRows;
                                },
                                padding: const EdgeInsets.only(
                                  top: 8,
                                  bottom: 24,
                                ),
                                itemCount: timeline.length + continuationRows,
                                itemBuilder: (context, reverseIndex) {
                                  if (reverseIndex < continuationRows &&
                                      remoteStatus) {
                                    return _remoteStatus(app, l);
                                  }
                                  if (reverseIndex < continuationRows) {
                                    return Padding(
                                      key: const ValueKey('chat-continuations'),
                                      padding: const EdgeInsets.all(20),
                                      child: Wrap(
                                        spacing: 8,
                                        children: [
                                          for (final child in continuations)
                                            OutlinedButton.icon(
                                              onPressed: app.busy
                                                  ? null
                                                  : () => _run(
                                                      () => app.switchBranch(
                                                        child,
                                                      ),
                                                    ),
                                              icon: const Icon(
                                                Icons.redo,
                                                size: 16,
                                              ),
                                              label: Text(
                                                '${l.continueAction} · ${child.text.characters.take(28)}',
                                              ),
                                            ),
                                        ],
                                      ),
                                    );
                                  }
                                  final index =
                                      timeline.length -
                                      1 -
                                      (reverseIndex - continuationRows);
                                  final entry = timeline[index];
                                  final message = entry.anchor;
                                  final date = DateFormat.yMMMd(
                                    l.localeName,
                                  ).format(message.wallTime);
                                  final previousDate = index == 0
                                      ? null
                                      : DateFormat.yMMMd(l.localeName).format(
                                          timeline[index - 1].anchor.wallTime,
                                        );
                                  return Column(
                                    key: ValueKey(message.id),
                                    children: [
                                      if (date != previousDate)
                                        Padding(
                                          padding: const EdgeInsets.symmetric(
                                            vertical: 16,
                                          ),
                                          child: Text(
                                            date,
                                            style: Theme.of(
                                              context,
                                            ).textTheme.labelSmall,
                                          ),
                                        ),
                                      entry.isAssistantTurn
                                          ? _timelineAssistant(entry, app, l)
                                          : _message(message, app, l),
                                    ],
                                  );
                                },
                              ),
                            ),
                          ),
                  ),
                ),
                if (app.pendingApproval != null) ToolApprovalSheet(app: app),
                if (app.errorCode != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(24, 8, 24, 8),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            _error(app.errorCode, l),
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            ),
                          ),
                        ),
                        if (app.canContinueAfterLimit)
                          TextButton(
                            key: const Key('continue-tools'),
                            onPressed: () => _run(app.continueAfterLimit),
                            child: Text(l.continueAction),
                          ),
                        if (app.canRetryContextCompaction)
                          TextButton(
                            onPressed: () => _run(app.retryContextCompaction),
                            child: Text(l.retry),
                          ),
                      ],
                    ),
                  ),
                if (app.selectedProvider == null && app.conversation != null)
                  TextButton(
                    onPressed: _chooseProvider,
                    child: Text(l.providerRemoved),
                  ),
                if (app.isCompactingContext ||
                    app.contextCompactionDeferred ||
                    app.contextCompacted)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      app.isCompactingContext
                          ? l.contextCompacting
                          : app.contextCompactionDeferred
                          ? l.contextCompactionDeferred
                          : l.contextCompacted,
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                  ),
                _composerPanel(app, l),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
