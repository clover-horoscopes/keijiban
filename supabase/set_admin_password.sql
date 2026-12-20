-- けーじばん：管理者パスワードを決める（変えるときも同じ）
-- 'ここに自分で決めたパスワード' の部分だけ書き換えて、Supabaseの「SQL Editor」で「Run」を押してください。
-- 実行したら、このパスワードは画面から消しておくと安心です。
insert into private.admin (id, pass_hash)
values (1, extensions.crypt('ここに自分で決めたパスワード', extensions.gen_salt('bf')))
on conflict (id) do update set pass_hash = excluded.pass_hash;
