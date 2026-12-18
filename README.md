# sync_engine

End-to-end encrypted synchronization engine for Flutter, using CloudKit as the remote store.

## Features

- `SyncCoordinator` manages the full synchronization lifecycle.
- Authenticated end-to-end encryption via `encrypt`: reads support AES-GCM and legacy AES-CBC; the write format is controlled by `init(writeAuthenticated:)` for staged migration.
- Sync record models (`SyncRecord`, `SyncStatus`, `SyncProgress`).
- Batch push (`SyncBatchPushResult`); all writes go through one serialized chain and never run concurrently.
- Optional durable outbox (`FileBackedStorage`): replays pending records after a crash.
- Master key managed by `KeyManager` in `lib/src/crypto/key_manager.dart`.
- Integrates `cloud_kit_database` as the remote storage backend.

## Conflict Policy

The engine itself does **not** resolve conflicts:

- **Push**: overwrites the CloudKit record by `recordName` (last write wins, no server version check).
- **Pull**: returns all records in the container; each record carries `updatedAt`.
- **Merge / dedupe / Last-Write-Wins is the caller's responsibility** when applying pulled records to the local database, based on `updatedAt`.

## Encryption Migration (CBC to GCM)

New writes default to **AES-CBC** so older shipped clients can still read them. Reads accept both GCM and CBC, and decryption failures never delete remote records.

- **Stage 1 (default)**: `init(containerId: ...)` reads GCM + CBC and writes CBC.
- **Stage 2 (after old clients are retired)**: `init(containerId: ..., writeAuthenticated: true)` switches writes to GCM.

Records are upgraded naturally on the next push after Stage 2; no bulk migration is needed.

## Durable Outbox (Optional)

The outbox is disabled by default (in-memory only). Pass a `StorageService` to enable it; `FileBackedStorage` is the recommended implementation:

```dart
SyncCoordinator.instance.init(
  containerId: ...,
  outboxStorage: FileBackedStorage(),
);
```

When enabled, `pushRecord` / `pushRecords` persist the record before enqueueing and remove it after a successful push. Pending entries are replayed on the next `init`.

## Installation

```yaml
dependencies:
  sync_engine:
    git:
      url: https://github.com/GunLabs/sync_engine.git
      ref: v0.1.0
```

## Usage

```dart
import 'package:sync_engine/sync_engine.dart';
```

## Dependencies

- `encrypt` — AES encryption (CBC / GCM).
- `flutter_secure_storage` — keychain / Keystore backend for the master key.
- `cloud_kit_database` — CloudKit database backend.
- `path_provider` — file path for `FileBackedStorage`.
- `framework` — logging (`LogService`) and storage interface (`StorageService`).

## Platform Support

| Platform | Notes |
|---|---|
| iOS | Syncs through CloudKit |
| macOS | Syncs through CloudKit |

## License

MIT
