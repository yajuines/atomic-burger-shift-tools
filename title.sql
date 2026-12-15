-- Optional job title shown under a person's name at the top of the app
-- (for example "Director of Operations"). Display only: it does not change
-- what anyone can see or do. That still comes from their role.
-- Nobody can edit it from the app; set it here in the SQL Editor.
alter table public.profiles add column if not exists title text;

-- Set a title (replace the email with the person's sign-in email):
-- update public.profiles set title = 'Director of Operations' where email = 'you@example.com';

-- Go back to showing their role:
-- update public.profiles set title = null where email = 'you@example.com';
