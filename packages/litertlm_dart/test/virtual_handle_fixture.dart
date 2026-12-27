// A VirtualConversationHandle over a client whose native side the test
// plays, shared by the virtual-session suites.
import 'dart:ffi';

import 'package:litertlm_dart/internal_io.dart';
import 'package:litertlm_dart/src/ffi/litert_lm_bindings.dart';

/// A virtual handle on [client] with the settings the suites share.
VirtualConversationHandle testVirtualHandle(
  LiteRtLmFfiClient client, {
  bool freshConversationEachTurn = false,
}) => VirtualConversationHandle(
  client: client,
  systemMessage: null,
  toolsJson: null,
  sampling: const Sampler(temperature: 1, topK: 40, topP: 0.95, randomSeed: 1),
  samplingExplicit: false,
  filterChannelContent: false,
  toolCallsOf: nativeToolCalls,
  freshConversationEachTurn: freshConversationEachTurn,
);

/// Plays [client]'s native side: each conversation it creates is recorded
/// with the history it was seeded with ([seeds]), each send in [sends].
({
  List<String?> seeds,
  List<NativeTurnStream<Pointer<LiteRtLmConversation>>> sends,
})
playNativeConversations(LiteRtLmFfiClient client) {
  final seeds = <String?>[];
  final sends = <NativeTurnStream<Pointer<LiteRtLmConversation>>>[];
  client
    ..virtualCreateForTest = (history) async {
      seeds.add(history);
      final c = Pointer<LiteRtLmConversation>.fromAddress(
        0x7000 + 16 * seeds.length,
      );
      client.registerLiveForTest(c);
      return c;
    }
    ..virtualSendForTest = (c) {
      final send = client.newTurnForTest(c);
      sends.add(send);
      return send;
    };
  return (seeds: seeds, sends: sends);
}

/// A user turn of plain text, sent as the live paths send one: a message
/// through [ConversationHandle.chatRawMessage], its raw chunks read as text.
extension SendText on ConversationHandle {
  Stream<String> sendText(String text) => chatRawMessage(
    LiteRtLmFfiClient.buildMessageJson(text),
  ).map(LiteRtLmFfiClient.extractTextFromResponse);
}
