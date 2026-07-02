-- Run after database_setup.sql in Supabase SQL Editor.
-- Every fixture is rolled back.

begin;
set local role anon;

select public.register_clipboard_device(
    repeat('a', 64),
    '00000000-0000-0000-0000-000000000001',
    'encrypted-profile-v1',
    1::smallint,
    repeat('s', 43)
);

do $$
begin
    begin
        perform public.get_clipboard_devices('not-a-channel');
        raise exception 'Malformed channel identifier was accepted by device fetch';
    exception when invalid_parameter_value then
        null;
    end;

    begin
        perform public.get_clipboard_items_paginated(
            upper(repeat('a', 64)), 50, null, null, null
        );
        raise exception 'Uppercase channel identifier was accepted by item fetch';
    exception when invalid_parameter_value then
        null;
    end;

    begin
        perform public.get_clipboard_items_after(
            repeat('a', 64), 50, now(), null
        );
        raise exception 'Incomplete ascending cursor was accepted';
    exception when invalid_parameter_value then
        null;
    end;

    begin
        perform public.register_clipboard_device(
            repeat('a', 64),
            '00000000-0000-0000-0000-000000000099',
            'encrypted-profile',
            1::smallint,
            'too-short'
        );
        raise exception 'Malformed device credential was accepted';
    exception when invalid_parameter_value then
        null;
    end;

    begin
        perform public.register_clipboard_device(
            repeat('a', 64),
            '00000000-0000-0000-0000-000000000099',
            repeat('p', 65537),
            1::smallint,
            repeat('v', 43)
        );
        raise exception 'Oversized device profile was accepted';
    exception when check_violation then
        null;
    end;
end;
$$;

-- The owner may idempotently update its encrypted profile.
select public.register_clipboard_device(
    repeat('a', 64),
    '00000000-0000-0000-0000-000000000001',
    'encrypted-profile-v2',
    1::smallint,
    repeat('s', 43)
);

do $$
begin
    if (
        select profile_ciphertext
          from public.get_clipboard_devices(repeat('a', 64))
         where device_id = '00000000-0000-0000-0000-000000000001'
    ) <> 'encrypted-profile-v2' then
        raise exception 'Owner profile update was not persisted';
    end if;

    begin
        perform public.register_clipboard_device(
            repeat('a', 64),
            '00000000-0000-0000-0000-000000000001',
            'foreign-update',
            1::smallint,
            repeat('x', 43)
        );
        raise exception 'Wrong-secret profile update was accepted';
    exception when insufficient_privilege then
        null;
    end;
end;
$$;

select public.register_clipboard_device(
    repeat('a', 64),
    '00000000-0000-0000-0000-000000000002',
    'encrypted-profile-device-2',
    1::smallint,
    repeat('t', 43)
);

select public.insert_clipboard_item(
    '10000000-0000-0000-0000-000000000001', repeat('a', 64),
    '00000000-0000-0000-0000-000000000001', repeat('s', 43),
    'text', 1::smallint, 'ciphertext-1', null, null, null
);
select public.insert_clipboard_item(
    '10000000-0000-0000-0000-000000000002', repeat('a', 64),
    '00000000-0000-0000-0000-000000000001', repeat('s', 43),
    'text', 1::smallint, 'ciphertext-2', null, null, null
);
select public.insert_clipboard_item(
    '10000000-0000-0000-0000-000000000003', repeat('a', 64),
    '00000000-0000-0000-0000-000000000002', repeat('t', 43),
    'image', 1::smallint, null,
    '10000000-0000-0000-0000-000000000003.enc', 'encrypted-thumbnail', 'image/png'
);

do $$
declare
    v_result jsonb;
begin
    select public.insert_clipboard_item(
        '10000000-0000-0000-0000-000000000001', repeat('a', 64),
        '00000000-0000-0000-0000-000000000001', repeat('s', 43),
        'text', 1::smallint, 'ciphertext-1', null, null, null
    ) into v_result;
    if v_result->>'status' <> 'already_present' then
        raise exception 'Identical retry was not idempotent: %', v_result;
    end if;

    begin
        perform public.insert_clipboard_item(
            '10000000-0000-0000-0000-000000000001', repeat('a', 64),
            '00000000-0000-0000-0000-000000000001', repeat('s', 43),
            'text', 1::smallint, 'changed-ciphertext', null, null, null
        );
        raise exception 'Changed payload reused an existing UUID';
    exception when unique_violation then
        null;
    end;

    begin
        perform public.insert_clipboard_item(
            '10000000-0000-0000-0000-000000000001', repeat('a', 64),
            '00000000-0000-0000-0000-000000000002', repeat('t', 43),
            'text', 1::smallint, 'ciphertext-1', null, null, null
        );
        raise exception 'Another device reused an existing UUID';
    exception when unique_violation then
        null;
    end;
end;
$$;

do $$
begin
    begin
        perform public.insert_clipboard_item(
            '10000000-0000-0000-0000-000000000004', repeat('a', 64),
            '00000000-0000-0000-0000-000000000001', repeat('x', 43),
            'text', 1::smallint, 'unauthorized', null, null, null
        );
        raise exception 'Wrong-secret item insertion was accepted';
    exception when insufficient_privilege then
        null;
    end;

    begin
        perform public.insert_clipboard_item(
            '10000000-0000-0000-0000-000000000005', repeat('a', 64),
            '00000000-0000-0000-0000-000000000001', repeat('s', 43),
            'text', 1::smallint, repeat('c', 6700001), null, null, null
        );
        raise exception 'Oversized encrypted text was accepted';
    exception when check_violation then
        null;
    end;

    begin
        perform public.insert_clipboard_item(
            '10000000-0000-0000-0000-000000000006', repeat('a', 64),
            '00000000-0000-0000-0000-000000000001', repeat('s', 43),
            'image', 1::smallint, null,
            '10000000-0000-0000-0000-000000000006.enc', repeat('t', 2000001),
            'image/png'
        );
        raise exception 'Oversized encrypted thumbnail was accepted';
    exception when check_violation then
        null;
    end;

    begin
        perform public.insert_clipboard_item(
            '10000000-0000-0000-0000-000000000007', repeat('a', 64),
            '00000000-0000-0000-0000-000000000001', repeat('s', 43),
            'image', 1::smallint, null, '../other-object.enc', null, 'image/png'
        );
        raise exception 'Invalid image storage path was accepted';
    exception when invalid_parameter_value then
        null;
    end;

    begin
        perform 1 from public.clipboard_device_credentials limit 1;
        raise exception 'anon could read credential hashes';
    exception when insufficient_privilege then
        null;
    end;
end;
$$;

select public.register_clipboard_device(
    repeat('b', 64),
    '00000000-0000-0000-0000-000000000003',
    'pagination-profile',
    1::smallint,
    repeat('u', 43)
);

reset role;

insert into public.clipboard_items (
    id, channel_id, device_id, kind, payload_version, ciphertext, created_at
)
select
    extensions.gen_random_uuid(),
    repeat('b', 64),
    '00000000-0000-0000-0000-000000000003',
    'text',
    1::smallint,
    'pagination-ciphertext',
    '2026-02-01 00:00:00+00'::timestamptz + make_interval(secs => value)
from generate_series(1, 101) as series(value);

set local role anon;

do $$
begin
    if (
        select count(*)
          from public.get_clipboard_items_paginated(
              repeat('b', 64), 1000, null, null, null
          )
    ) <> 100 then
        raise exception 'Pagination upper cap was not enforced';
    end if;

    if (
        select count(*)
          from public.get_clipboard_items_paginated(
              repeat('b', 64), 0, null, null, null
          )
    ) <> 1 then
        raise exception 'Pagination lower cap was not enforced';
    end if;

    if (
        select count(*)
          from public.get_clipboard_items_after(
              repeat('b', 64), 1000, null, null
          )
    ) <> 100 then
        raise exception 'Ascending catch-up upper cap was not enforced';
    end if;
end;
$$;

reset role;
update public.clipboard_items
   set created_at = '2026-01-01 00:00:00+00'
 where channel_id = repeat('a', 64);
set local role anon;

do $$
declare
    v_ids uuid[];
begin
    if (
        select count(*)
          from public.get_clipboard_items_paginated(
            repeat('a', 64), 50, null, null,
            '00000000-0000-0000-0000-000000000001'
          )
    ) <> 2 then
        raise exception 'Device filtering returned the wrong rows';
    end if;

    select array_agg(id order by created_at desc, id desc)
      into v_ids
      from public.get_clipboard_items_paginated(
        repeat('a', 64), 2, null, null, null
      );
    if v_ids <> array[
        '10000000-0000-0000-0000-000000000003'::uuid,
        '10000000-0000-0000-0000-000000000002'::uuid
    ] then
        raise exception 'First keyset page was incorrect: %', v_ids;
    end if;

    select array_agg(id order by created_at desc, id desc)
      into v_ids
      from public.get_clipboard_items_paginated(
        repeat('a', 64), 2,
        '2026-01-01 00:00:00+00',
        '10000000-0000-0000-0000-000000000002',
        null
      );
    if v_ids <> array['10000000-0000-0000-0000-000000000001'::uuid] then
        raise exception 'Second keyset page was incorrect: %', v_ids;
    end if;

    select array_agg(id order by created_at asc, id asc)
      into v_ids
      from public.get_clipboard_items_after(
        repeat('a', 64), 2, null, null
      );
    if v_ids <> array[
        '10000000-0000-0000-0000-000000000001'::uuid,
        '10000000-0000-0000-0000-000000000002'::uuid
    ] then
        raise exception 'First ascending catch-up page was incorrect: %', v_ids;
    end if;

    select array_agg(id order by created_at asc, id asc)
      into v_ids
      from public.get_clipboard_items_after(
        repeat('a', 64), 2,
        '2026-01-01 00:00:00+00',
        '10000000-0000-0000-0000-000000000002'
      );
    if v_ids <> array['10000000-0000-0000-0000-000000000003'::uuid] then
        raise exception 'Second ascending catch-up page was incorrect: %', v_ids;
    end if;
end;
$$;

reset role;
rollback;

do $$
declare
    v_public boolean;
    v_file_size_limit bigint;
    v_allowed_mime_types text[];
begin
    select buckets.public, buckets.file_size_limit, buckets.allowed_mime_types
      into v_public, v_file_size_limit, v_allowed_mime_types
      from storage.buckets as buckets
     where buckets.id = 'clipboard-images';

    if v_public then
        raise exception 'Clipboard image bucket is public';
    end if;
    if v_file_size_limit <> 51000000 then
        raise exception 'Clipboard image file-size limit is incorrect';
    end if;
    if v_allowed_mime_types <> array['application/octet-stream']::text[] then
        raise exception 'Clipboard image MIME allowlist is incorrect';
    end if;
end;
$$;

select 'ClipSync database verification passed' as result;
