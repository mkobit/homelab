# ADR 0011 — Ebooks and audiobooks

Status: **Accepted** (`homelab-rw8.9`). Build it after the other apps.

## Service selection

| Option | Capabilities | Decision |
| :--- | :--- | :--- |
| Audiobookshelf | Streams audiobooks, syncs progress per user, supports offline listening in its mobile app, and has a basic ebook reader. An ebook and its audiobook can share one catalog entry with separate progress. | Use one Audiobookshelf instance for the first release. [Audiobookshelf overview](https://audiobookshelf.org/docs/documentation/introduction/) and [ebook support](https://audiobookshelf.org/docs/documentation/libraries/book-library/ebooks/) |
| Calibre-Web | Browses, reads, and downloads ebooks from a Calibre library and supports Kobo integration. Audiobook playback and listening progress would still need a separate service. | Revisit if Kobo sync, a Calibre catalog, or richer ebook management becomes a requirement. A second service would add another database, login, and upgrade path. [Calibre-Web documentation](https://github.com/janeczku/calibre-web#readme) |

Use EPUB for the first release's reading and progress checks. Audiobookshelf tracks reading progress for the primary ebook only, and AZW3 and MOBI lack progress tracking. [Audiobookshelf ebook support](https://audiobookshelf.org/docs/documentation/libraries/book-library/ebooks/)

## Access and enable toggle

Implement `homelab.audiobookshelf.enable` in `homelab-rw8.10`. Default it to false. Enable the unprivileged Podman service, its dedicated Tailscale sidecar, and its monitoring hooks together. Disabling the service stops its listener and sidecar and preserves the files and application state.

Publish the container on the NAS loopback interface only, for example `127.0.0.1:13378`. Use the existing sidecar module to serve HTTPS on TCP 443 within the tailnet. Give the sidecar its own `tag:books` and grant TCP 443 to the tailnet administrators and `group:family` only. Keep Funnel, router forwarding, LAN exposure, travel TV, and shared-node access disabled. The service runs outside the torrent VPN namespace. [Tailscale Serve](https://tailscale.com/docs/features/tailscale-serve), [sidecar module](../../modules/tailscale-sidecar.nix), and [tailnet policy](../../config/tailscale/policy.hujson)

Require individual Audiobookshelf accounts behind Tailscale. Give household members regular reader accounts and reserve catalog administration for the owner. Restrict tailnet access to administrators during first-run setup. Grant family access after the owner creates the first administrator and verifies that unauthenticated clients cannot read the library. Handle provisioned secrets with SOPS under [ADR 0002](0002-secrets-and-custody.md). [Audiobookshelf user management](https://audiobookshelf.org/docs/documentation/server-management/user-management/)

## Files and backups

Use one books directory within the existing `<data pool>/documents` ZFS dataset. Resolve its absolute path from host configuration after storage provisioning. Keep one directory per title under `books/<author>/<title>/`. Store an EPUB and its audio files together when they are editions of the same title. Mount only the books directory in Audiobookshelf, read-only. Add or change source files from the host's authorized import path. [ADR 0004](0004-backups-and-volume-isolation.md) and [Audiobookshelf book directory structure](https://audiobookshelf.org/docs/documentation/libraries/book-library/directory-structure/)

Keep Audiobookshelf's writable `/config` and `/metadata` on local NVMe. The SQLite database lives under `/config` and contains application state such as accounts and progress. Keep the library path inside the container stable across restores. [Audiobookshelf volume layout](https://audiobookshelf.org/docs/documentation/install/docker/)

Use the documents dataset's existing Sanoid policy and send the read-only snapshot to the existing Restic repository. Use the ADR 0004 backup preparation window to quiesce the app, export SQLite with `sqlite3 .backup`, validate the export with `PRAGMA integrity_check`, and stage it atomically with any non-regenerable metadata and cover images. Pin the application version for the restore drill and restart the app before offsite upload. Exclude cache, logs, and duplicate backup archives. The upstream database backup covers application state and stored cover images, so the ZFS snapshot remains the backup source for book files. [ADR 0004](0004-backups-and-volume-isolation.md) and [Audiobookshelf backup scope](https://audiobookshelf.org/docs/documentation/server-management/backups/)

## Alerting and observability

- Register the app, sidecar, and any independent backup preparation unit with the ADR 0007 systemd failure hook when enabled. If preparation runs inside the existing backup unit, use that unit's failure alert. Keep the existing backup heartbeat. [ADR 0007](0007-alerting-and-notifications.md)
- Add the app to ADR 0008 Podman monitoring. Collect container state and resource use with the existing collector and run a local, bounded HTTP availability probe. Keep metrics on the host and avoid using a library scan as a probe. [ADR 0008](0008-observability-and-logging.md)
- Capture service output in bounded journald. Cap or rotate Audiobookshelf's persistent log files under `/metadata/logs`. Exclude both log stores from offsite backup. Inspect logs over Tailscale SSH. [ADR 0008](0008-observability-and-logging.md) and [Audiobookshelf logs](https://audiobookshelf.org/docs/documentation/server-management/server-logs/)

## Verification before live use

- In the VM, verify the disabled and enabled configurations, loopback binding, and read-only book mount. Import a small EPUB and audiobook fixture and verify reading, playback, and progress after a service restart.
- Verify that an authorized tailnet client can sign in and stream over HTTPS, and that a regular account can download an audiobook and play it offline. Check that unauthorized tailnet identities, a LAN client, and clients outside the tailnet cannot access the service.
- Verify that an app failure triggers the existing alert path, monitoring sees a failed HTTP probe, and restarting the app returns the probe to healthy without a scan.
- In the periodic restore drill, restore a roughly 100 MB sample with book files plus the staged SQLite export and metadata. Check the sample file checksums and SQLite integrity. Start the pinned release in an isolated environment and verify that a recovered account can open the restored title and resume progress.

Review service selection, storage layout, and the proposed family access grant in `homelab-rw8.9` before implementation. Apply the repository Security / Design Gate to the tailnet policy and backup changes.
