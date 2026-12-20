## 0.2.2
- `AnySyncAccount.backfillVectors` refuses an input with its own `visionTokensPerImage`; needs Flutter 3.47.

## 0.2.1
- A local prebuilt override missing a library fails the build.

## 0.2.0
- Breaking: any-sync-sdk 0.8.3; 0.1 locations are refused, not migrated.
- `AnySyncAccount.deleteLocation` deletes the documents this device has, then the location.
- Editor bodies are off by default: `AnySyncAccount.open(writeDisplayBody: true)` turns them on.
- LAN discovery on Android (own mDNS, Wi-Fi multicast lock) and Apple (dns_sd).
- Breaking: `AnySyncP2p.lan(serviceName:)` must be a DNS-SD type `_name._tcp` (1-15 characters, no edge hyphen).
- `AnySyncLifecycle(onFailure:)` reports failed suspends and resumes; retryable resumes are retried.
- `AnySyncAccount.resume()` waits for the open locations' spaces to load, as opening does.
- On Android, `AnySyncAccount.suspend()` cancels calls and space loads at once instead of waiting 25 s.

## 0.1.0
- First release, experimental: a RAG vector-store provider over any-sync spaces, native only (#851).
