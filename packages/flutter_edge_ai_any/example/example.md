# flutter_edge_ai_any example

Open an account, create a space and open a RAG index on one of its
locations (from the README's "Use" section, which also covers the network,
deletion and upgrade rules):

```dart
final account = await AnySyncAccount.open(
  dataDirectory: '$support/any/sdk',
  indexDirectory: '$support/any/index',   // one per account; derived data
  mnemonic: mnemonic,                     // AnySyncAccount.newMnemonic(), kept by the app
  deviceKey: deviceKey,                   // newDeviceKey(); store it "this device only"
  nodeConfYaml: nodeConf,
  localEncryptionKey: key32,              // optional: encrypts the index files
);
final space = await account.createSpace('notes');
final location = AnySyncLocation(spaceId: space.id, indexName: 'notes');
final rag = FlutterEdgeAiRag(providers: [AnyVectorStoreProvider(account)]);
final index = await rag.open(
  spec: VectorStoreSpec(
    providerId: AnyVectorStoreProvider.providerId,
    location: location.value,             // any:<spaceId>/<indexName>
    enableTextSearch: true,
  ),
  embedder: embedder,
);
```

Another device of the same account finds the space with
`account.spaces(sync: true)` and opens the same location.
