# ClipSync

ClipSync is an experimental, open-source clipboard synchronization tool for personal macOS devices. It encrypts clipboard payloads before relaying and storing them through a Supabase project that you control.

ClipSync is accountless and optimized for one person or a small trusted group using a dedicated Supabase project. It is not a hostile multi-tenant service: anyone who obtains the project's URL and publishable key can enumerate encrypted rows and metadata and can abuse permitted Storage operations. Use a generated channel secret, keep project credentials private, and review the security boundaries below before deployment.



&nbsp;

![App Screenshot](assets/hero.png)

&nbsp;
## Features

- **Personal Self-Hosting**: Connect a dedicated Supabase project without maintaining ClipSync user accounts or an SMTP server.
- **Manual & Auto Sync Modes**: Choose to either automatically upload clipboard items or strictly manual sync by clicking the cloud icon.
- **End-to-End Encrypted**: Uses Argon2 for key derivation and AES-GCM for payload encryption.
- **Accountless Channels**: Devices using the same secret derive the same channel identifier and encryption keys.
- **Strict Data State Management**: Built-in state machine for robust failure retries (`local`, `syncing`, `synced`, `failed`).
- **Always-On Background Architecture**: Bypasses macOS "App Nap" using a resilient background `Task` loop, guaranteeing clipboard polling never sleeps when minimized.
- **Memory Efficient**: Limits local history to 200 items and leverages SwiftData's external storage (`@Attribute(.externalStorage)`) to persist image data to disk, minimizing runtime memory footprint (typically sits around ~100MB regardless of image count). Thumbnails are generated for smooth scrolling.
- **Safe Deletion**: Deleting an item securely halts any active network sync tasks before deleting local data.
- **Smart Catch-up**: Reconnect after being offline to fetch items you missed while disconnected.
---

## How Security Works

ClipSync encrypts clipboard payloads locally, but Supabase still mediates communication and observes metadata. It is not peer-to-peer.

1. **Key Derivation:** Your secret password is fed into `Argon2id` (a memory-hard hashing function) to derive a strong Master Key.
2. **Channel Generation:** The Master Key is used via HKDF to generate a deterministic 64-character `channel_id`. Devices with the same password generate the exact same channel ID.
3. **Payload Encryption:** The actual clipboard contents (text or image data) are encrypted locally using AES-256-GCM before ever leaving your device.
4. **Data Transmission:** Ciphertext is sent to Supabase together with channel/device identifiers, timestamps, item kind, MIME type, sizes, and Storage paths.
5. **Decryption:** Other devices in the channel receive the encrypted blob and decrypt it locally using their locally-derived AES key.

### Security Boundary

- Clipboard text and image payloads are encrypted before upload to Supabase.
- Local clipboard history contains plaintext or image data in the macOS user's SwiftData store. Protect the Mac account and disk accordingly.
- The Supabase URL and publishable key are client configuration, not authorization secrets. If they leak, an attacker can collect ciphertext/metadata and upload objects allowed by the current policies.
- Current database read policies intentionally permit clients holding the project URL and publishable key to enumerate encrypted rows and visible metadata. End-to-end encryption, a strong channel secret, and a dedicated personal project are the confidentiality boundary; this design is not suitable for hostile multi-tenant deployment.
- Storage access is bucket-wide for the `clipboard-images` bucket. Removing an item locally does not guarantee deletion of its encrypted cloud object, and leaked project configuration can permit Storage abuse. Empty the bucket through Supabase when cloud deletion is required.
- A weak custom channel secret can be tested offline against collected ciphertext. The generated 256-bit secret is the recommended setup path.
- Every device sharing a channel secret can decrypt that channel's history. There is currently no member revocation or per-user authorization.
- Use one dedicated Supabase project per person or trusted group. A VPN or firewall around a self-hosted deployment provides a stronger accountless boundary.

The deferred organization authorization design is documented in [`SELF_HOSTED_AUTHORIZATION_ARCHITECTURE.md`](SELF_HOSTED_AUTHORIZATION_ARCHITECTURE.md). It is not part of the current personal-use release.

---

## Getting Started

### Prerequisites
- macOS 14.6+
- Xcode 15.0+
- A [Supabase](https://supabase.com) Project

### 1. Database Setup (Supabase)
Run the canonical [`database_setup.sql`](ClipSync/Resources/database_setup.sql) in Supabase SQL Editor.

This release uses a fresh, intentionally incompatible cloud schema. For an upgrade:

1. Quit every old ClipSync client.
2. Empty the `clipboard-images` bucket in Supabase Storage.
3. Run `database_setup.sql`.
4. Install the new build on every device and reconnect each installation.

Local clipboard history is not removed by this cloud reset.

### 2. Build & Run
1. Clone this repository and open `ClipSync.xcodeproj` in Xcode.
2. Build and Run the app (`Cmd + R`).
3. Click the ClipSync icon in your macOS Menu Bar.
4. Enter your Supabase URL and publishable key. Use the generated E2E secret for a new channel, or paste the same secret from an existing device.
5. Hit **Connect** and start copying!

### Personal Deployment Checklist

- Use a dedicated Supabase project rather than sharing one with unrelated applications.
- Keep the generated channel secret and project configuration out of screenshots, logs, and public issue reports.
- Configure project budget alerts or self-hosted disk monitoring. Per-object limits do not prevent total Storage abuse after credential leakage.
- Rotate to a fresh project/channel after suspected project-key or channel-secret exposure.
- Consider restricting a self-hosted Supabase deployment to your private network or VPN.

---

## Screenshots



| Menu Bar Popover | Setup Screen |
| :---: | :---: |
| ![Menu Bar](assets/popover.png) | ![Setup](assets/settings.png) |

---

## Tech Stack
- **UI:** SwiftUI
- **Database / Local Cache:** SwiftData
- **Backend / Realtime Sync:** [Supabase](https://supabase.com) & PostgreSQL
- **Cryptography:** CryptoKit & [Argon2Swift](https://github.com/tmthecoder/Argon2Swift)

## Project Policies

- [Security policy](SECURITY.md)
- [Contributing guide](CONTRIBUTING.md)
- [Code of Conduct](CODE_OF_CONDUCT.md)
- [Third-party notices](THIRD_PARTY_NOTICES.md)
- [MIT License](LICENSE)

---
