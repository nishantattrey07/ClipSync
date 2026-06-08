import SwiftUI

public struct InstructionsView: View {
    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("How to Set Up ClipSync")
                    .font(.title)
                    .fontWeight(.bold)
                
                Text("ClipSync uses Supabase as a fast, real-time backend to sync your clipboard between devices.")
                    .foregroundColor(.secondary)
                
                StepView(
                    number: 1,
                    title: "Create a Supabase Project",
                    description: "Go to supabase.com and create a new project. Wait a few minutes for the database to provision."
                )
                
                StepView(
                    number: 2,
                    title: "Run the Setup SQL",
                    description: "In your Supabase dashboard, click 'SQL Editor' in the left sidebar and run the following script to create the required tables:",
                    code: """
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
                        device_name text,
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
                    
                    create or replace function public.get_clipboard_items_paginated(
                      p_channel_id text, p_limit int default 50,
                      p_before_timestamp timestamptz default null,
                      p_device_id text default null
                    )
                    returns setof public.clipboard_items
                    language sql
                    security definer
                    as $$
                      select * from public.clipboard_items
                      where channel_id = p_channel_id
                      and (p_before_timestamp is null or created_at < p_before_timestamp)
                      and (p_device_id is null or device_id = p_device_id)
                      order by created_at desc
                      limit p_limit;
                    $$;
                    
                    create or replace function public.insert_clipboard_item(
                      p_id uuid, p_channel_id text, p_device_id text, p_kind text,
                      p_ciphertext text default null, p_image_url text default null, p_metadata text default null, p_iv text default null, p_salt text default null,
                      p_device_name text default null
                    )
                    returns void
                    language sql
                    security definer
                    as $$
                      insert into public.clipboard_items (id, channel_id, device_id, kind, ciphertext, image_url, metadata, iv, salt, device_name)
                      values (p_id, p_channel_id, p_device_id, p_kind, p_ciphertext, p_image_url, p_metadata, p_iv, p_salt, p_device_name);
                    $$;
                    
                    -- Create the storage bucket for images
                    insert into storage.buckets (id, name, public) values ('clipboard-images', 'clipboard-images', false) on conflict do nothing;
                    
                    create policy "Allow all access to clipboard-images" on storage.objects for all using ( bucket_id = 'clipboard-images' );
                    """
                )
                
                StepView(
                    number: 3,
                    title: "Get your API Keys",
                    description: "1. Click 'Data API' under Integrations in the left sidebar. Copy the 'API URL' (you only need the https://...supabase.co part).\n2. Click the Gear icon (Project Settings) at the bottom left ➔ 'API Keys'. Click the 'Legacy' tab and copy the 'anon public' key."
                )
                
                StepView(
                    number: 4,
                    title: "Choose an E2E Secret",
                    description: "Think of a strong password (e.g., 'MySuperSecretClipboardKey'). You will use this exact same password on all your devices. ClipSync uses this to encrypt your clipboard locally on your Mac so that Supabase can never read your data."
                )
                
                Text("Once you have these 3 pieces of info, head over to the Home tab to connect!")
                    .font(.headline)
                    .padding(.top)
            }
            .padding(24)
        }
    }
}

struct StepView: View {
    let number: Int
    let title: String
    let description: String
    var code: String? = nil
    
    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            ZStack {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 32, height: 32)
                Text("\(number)")
                    .font(.headline)
                    .foregroundColor(.white)
            }
            
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.headline)
                
                Text(description)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                
                
                if let code = code {
                    ZStack(alignment: .topTrailing) {
                        Text(code)
                            .font(.system(.caption, design: .monospaced))
                            .padding()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.black.opacity(0.1))
                            .cornerRadius(8)
                        
                        Button(action: {
                            let pasteboard = NSPasteboard.general
                            pasteboard.clearContents()
                            pasteboard.setString(code, forType: .string)
                        }) {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 14))
                                .foregroundColor(.secondary)
                                .padding(8)
                                .background(Color(nsColor: .windowBackgroundColor))
                                .clipShape(Circle())
                                .shadow(radius: 2)
                        }
                        .buttonStyle(.plain)
                        .padding([.top, .trailing], 8)
                    }
                }
            }
        }
    }
}
