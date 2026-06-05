# ClipSync

ClipSync is a secure, end-to-end encrypted, multi-device clipboard synchronization tool for macOS built natively with SwiftUI. 

Instead of relying on accounts or sign-ups, ClipSync uses zero-knowledge architecture. By entering the same secret password on multiple devices, they automatically form a secure peer-to-peer syncing network using Supabase Realtime, with military-grade encryption ensuring your data is completely unreadable to anyone else—even the database.



&nbsp;

![App Screenshot](assets/hero.png)

&nbsp;
## Features

- **Production-Grade Reliability**: Fully rewritten boundary-driven architecture separating local clipboard monitoring from remote synchronization.
- **Manual & Auto Sync Modes**: Choose to either automatically upload clipboard items or strictly manual sync by clicking the cloud icon.
- **End-to-End Encrypted**: Uses Argon2 for key derivation and AES-GCM for payload encryption.
- **Accountless & Zero-Knowledge**: No sign-ups required. Your secret password generates your database channel and encryption keys mathematically.
- **Strict Data State Management**: Built-in state machine for robust failure retries (`local`, `syncing`, `synced`, `failed`).
- **Always-On Background Architecture**: Bypasses macOS "App Nap" using a resilient background `Task` loop, guaranteeing clipboard polling never sleeps when minimized.
- **Memory Efficient**: Limits local history to 200 items and leverages SwiftData's external storage (`@Attribute(.externalStorage)`) to persist image data to disk, minimizing runtime memory footprint (typically sits around ~100MB regardless of image count). Thumbnails are generated for smooth scrolling.
- **Safe Deletion**: Deleting an item securely halts any active network sync tasks before deleting local data.
- **Smart Catch-up**: Reconnect after being offline to fetch items you missed while disconnected.
---

## How Security Works

ClipSync is built on the principle that the server should know *nothing* about your data or who is communicating.

1. **Key Derivation:** Your secret password is fed into `Argon2id` (a memory-hard hashing function) to derive a strong Master Key.
2. **Channel Generation:** The Master Key is used via HKDF to generate a deterministic 64-character `channel_id`. Devices with the same password generate the exact same channel ID.
3. **Payload Encryption:** The actual clipboard contents (text or image data) are encrypted locally using AES-256-GCM before ever leaving your device.
4. **Data Transmission:** The encrypted blob is sent to Supabase. The server only sees encrypted gibberish assigned to an anonymous channel ID.
5. **Decryption:** Other devices in the channel receive the encrypted blob and decrypt it locally using their locally-derived AES key.

---

## Getting Started

### Prerequisites
- macOS 14.0+
- Xcode 15.0+
- A [Supabase](https://supabase.com) Project

### 1. Database Setup (Supabase)
Create a new Supabase project and run the following SQL snippet in the SQL Editor to set up the necessary table and Realtime configurations:

```sql
drop table if exists public.clipboard_items cascade;

create table public.clipboard_items (
    id uuid primary key,
    device_id text not null,
    channel_id text not null,
    kind text not null,
    content text,
    ciphertext text,
    image_url text,
    metadata text,
    iv text,
    salt text,
    created_at timestamp with time zone default timezone('utc'::text, now()) not null
);

alter publication supabase_realtime add table public.clipboard_items;

create or replace function public.get_clipboard_items(p_channel_id text, p_limit int default 50, p_after_id uuid default null)
returns setof public.clipboard_items
language sql
security definer
as $$
  select * from public.clipboard_items
  where channel_id = p_channel_id
  and (p_after_id is null or created_at > (select created_at from public.clipboard_items where id = p_after_id))
  order by created_at desc
  limit p_limit;
$$;

create or replace function public.insert_clipboard_item(
  p_id uuid, p_channel_id text, p_device_id text, p_kind text,
  p_ciphertext text default null, p_image_url text default null, p_metadata text default null, p_iv text default null, p_salt text default null
)
returns void
language sql
security definer
as $$
  insert into public.clipboard_items (id, channel_id, device_id, kind, ciphertext, image_url, metadata, iv, salt)
  values (p_id, p_channel_id, p_device_id, p_kind, p_ciphertext, p_image_url, p_metadata, p_iv, p_salt);
$$;

insert into storage.buckets (id, name, public) values ('clipboard-images', 'clipboard-images', false) on conflict do nothing;
create policy "Allow all access to clipboard-images" on storage.objects for all using ( bucket_id = 'clipboard-images' );
```

### 2. Build & Run
1. Clone this repository and open `ClipSync.xcodeproj` in Xcode.
2. Build and Run the app (`Cmd + R`).
3. Click the ClipSync icon in your macOS Menu Bar.
4. Enter your Supabase URL, Anon Key, and a strong secret password.
5. Hit **Connect** and start copying!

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

---


