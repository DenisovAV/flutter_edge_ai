import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'memory_chat/memory_chat_app.dart';
import 'memory_chat/memory_chat_controller.dart';
import 'memory_chat/memory_chat_recall.dart';
import 'memory_chat/memory_chat_transcripts.dart';

/// Memory chat: a chat that remembers earlier conversations.
///
/// Every finished exchange is added to a SQLite RAG index with text search
/// on; before each message, a hybrid search (vector + full text, fused by
/// reciprocal rank) over the OTHER conversations picks up to three exchanges,
/// which the model gets as a short block before the message. The screen shows
/// which ones were used. Conversations are saved with
/// `MessageTranscriptCodec` and reopened by replaying them into a new session
/// (`clearHistory(replayHistory:)`).
///
/// Uses the active language model and the active embedding model.
class MemoryChatScreen extends StatefulWidget {
  const MemoryChatScreen({super.key, this.open, this.close});

  /// Defaults to [openMemoryChat].
  final Future<MemoryChatController> Function()? open;

  /// Defaults to [closeMemoryChat].
  final Future<void> Function(MemoryChatController controller)? close;

  @override
  State<MemoryChatScreen> createState() => _MemoryChatScreenState();
}

class _MemoryChatScreenState extends State<MemoryChatScreen> {
  MemoryChatController? _controller;
  Object? _error;
  bool _busy = false;
  String? _pendingUser;
  String _partial = '';
  List<RecalledExchange> _pendingRecall = const [];
  final _input = TextEditingController();
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  Future<void> _open() async {
    try {
      final controller = await (widget.open ?? openMemoryChat)();
      if (!mounted) {
        await (widget.close ?? closeMemoryChat)(controller);
        return;
      }
      setState(() => _controller = controller);
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  @override
  void dispose() {
    final controller = _controller;
    if (controller != null) {
      unawaited((widget.close ?? closeMemoryChat)(controller));
    }
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final controller = _controller;
    final text = _input.text.trim();
    if (controller == null || text.isEmpty || _busy) return;
    _input.clear();
    setState(() {
      _busy = true;
      _pendingUser = text;
      _partial = '';
      _pendingRecall = const [];
    });
    try {
      await controller.send(
        text,
        onRecalled: (recalled) {
          if (mounted) setState(() => _pendingRecall = recalled);
        },
        onPartial: (partial) {
          if (mounted) setState(() => _partial = partial);
        },
      );
    } catch (e) {
      _snack('The reply failed: $e');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _pendingUser = null;
        });
      }
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (e) {
      _snack('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _showSaved() async {
    final controller = _controller;
    if (controller == null || _busy) return;
    final List<SavedConversation> saved;
    try {
      saved = await controller.transcripts.list();
    } catch (e) {
      _snack('Could not read the saved conversations: $e');
      return;
    }
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      builder: (sheet) => SafeArea(
        child: saved.isEmpty
            ? const Padding(
                padding: EdgeInsets.all(24),
                child: Text('No saved conversations yet.'),
              )
            : ListView(
                shrinkWrap: true,
                children: [
                  for (final conversation in saved)
                    ListTile(
                      key: Key('memory-chat-saved-${conversation.id}'),
                      title: Text(conversation.title),
                      subtitle: Text(
                        '${conversation.messageCount} messages · '
                        '${_date(conversation.updatedAt)}',
                      ),
                      selected: conversation.id == controller.conversationId,
                      onTap: () {
                        Navigator.of(sheet).pop();
                        unawaited(_run(() => controller.open(conversation.id)));
                      },
                      trailing: IconButton(
                        tooltip: 'Delete and forget',
                        icon: const Icon(Icons.delete_outline),
                        onPressed: () {
                          Navigator.of(sheet).pop();
                          unawaited(
                            _run(() => controller.delete(conversation.id)),
                          );
                        },
                      ),
                    ),
                ],
              ),
      ),
    );
  }

  static String _date(DateTime time) {
    final local = time.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Memory Chat'),
        actions: [
          IconButton(
            key: const Key('memory-chat-saved'),
            tooltip: 'Saved conversations',
            icon: const Icon(Icons.history),
            onPressed: controller == null || _busy ? null : _showSaved,
          ),
          IconButton(
            key: const Key('memory-chat-new'),
            tooltip: 'New conversation',
            icon: const Icon(Icons.add_comment_outlined),
            onPressed: controller == null || _busy
                ? null
                : () => _run(controller.newConversation),
          ),
        ],
      ),
      body: switch ((controller, _error)) {
        (_, final Object error) => Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text('$error', textAlign: TextAlign.center),
          ),
        ),
        (null, _) => const Center(child: CircularProgressIndicator()),
        (final MemoryChatController controller, _) => Column(
          children: [
            Expanded(child: _transcript(controller)),
            _inputRow(),
          ],
        ),
      },
    );
  }

  Widget _transcript(MemoryChatController controller) {
    final turns = controller.turns;
    final pending = _pendingUser;
    if (turns.isEmpty && pending == null) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            'Tell me something in one conversation, start a new one, and ask '
            'about it: what is recalled from earlier conversations is shown '
            'under your message.',
            textAlign: TextAlign.center,
          ),
        ),
      );
    }
    return ListView(
      controller: _scroll,
      padding: const EdgeInsets.all(12),
      children: [
        for (final turn in turns) ...[
          _bubble(turn.user, user: true),
          if (turn.recalled.isNotEmpty) _recalled(turn.recalled),
          _bubble(turn.reply, user: false),
        ],
        if (pending != null) ...[
          _bubble(pending, user: true),
          if (_pendingRecall.isNotEmpty) _recalled(_pendingRecall),
          _bubble(_partial.isEmpty ? '…' : _partial, user: false),
        ],
      ],
    );
  }

  Widget _bubble(String text, {required bool user}) {
    final scheme = Theme.of(context).colorScheme;
    return Align(
      alignment: user ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 4),
        padding: const EdgeInsets.all(12),
        constraints: const BoxConstraints(maxWidth: 560),
        decoration: BoxDecoration(
          color: user ? scheme.primaryContainer : scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(12),
        ),
        child: SelectableText(text),
      ),
    );
  }

  Widget _recalled(List<RecalledExchange> recalled) => Card(
    key: const Key('memory-chat-recalled'),
    margin: const EdgeInsets.symmetric(vertical: 4),
    child: ExpansionTile(
      dense: true,
      leading: const Icon(Icons.psychology_outlined),
      title: Text(
        'Recalled ${recalled.length} '
        '${recalled.length == 1 ? 'exchange' : 'exchanges'} from earlier '
        'conversations',
      ),
      children: [
        for (final exchange in recalled)
          ListTile(
            dense: true,
            title: Text(exchange.text),
            subtitle: Text(
              'vector rank ${exchange.vectorRank ?? '-'} · '
              'text rank ${exchange.textRank ?? '-'} · '
              'RRF ${exchange.score.toStringAsFixed(4)}',
            ),
          ),
      ],
    ),
  );

  Widget _inputRow() => SafeArea(
    child: Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              key: const Key('memory-chat-input'),
              controller: _input,
              enabled: !_busy,
              minLines: 1,
              maxLines: 4,
              textInputAction: TextInputAction.send,
              onSubmitted: (_) => _send(),
              decoration: const InputDecoration(
                hintText: 'Message',
                border: OutlineInputBorder(),
              ),
            ),
          ),
          const SizedBox(width: 8),
          IconButton.filled(
            key: const Key('memory-chat-send'),
            tooltip: 'Send',
            icon: _busy
                ? const SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.send),
            onPressed: _busy ? null : _send,
          ),
        ],
      ),
    ),
  );
}
