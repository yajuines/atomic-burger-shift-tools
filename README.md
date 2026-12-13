# Atomic Burger shift tools

A phone-first site where crew record prep for the Baton Rouge and Prairieville stores. Crew create their own logins, and a manager approves each person before they can save entries or see reports and photos.

## Files
- `index.html`: the whole site (sign-in, prep tracker, saved entries, crew approvals)
- `config.js`: your Supabase Project URL and anon key (both public by design)
- `schema.sql`: database tables, access rules and the private photo bucket

## One-time setup (about 10 minutes)
1. **Supabase project**: create one at supabase.com. In SQL Editor, paste all of `schema.sql` and click Run.
2. **Sign-up settings**: in Authentication > Sign In / Providers > Email, turn **off** "Confirm email". Managers approve people instead, and Supabase's built-in email only sends a few messages per hour.
3. **Site address**: in Authentication > URL Configuration, set Site URL to the site's web address. This is what makes password-reset links work.
4. **config.js**: paste the Project URL and anon public key from Project Settings > API.
5. **Become the first manager**: create your own account on the site, then run this once in SQL Editor with your email:
   `update public.profiles set role = 'manager', approved = true where email = 'you@example.com';`
6. After that, approve everyone else from the **Crew** tab on the site.

## Who can see what
Run `roles.sql` after `schema.sql` to turn on roles, announcements and messages.

| | Crew | Team leader | Manager |
|---|---|---|---|
| Record prep | Own store | Own store | Both stores |
| See prep entries and photos | Own store, today and yesterday | Own store, all history | Both stores |
| Announcements | Read (own store and all-store posts) | Read, and post to own store | Read and post to either or both stores |
| Messages | Private conversation with managers | Private conversation with managers | Read and reply to everyone |
| Approve new crew | No | Own store | Yes |
| Change roles, stores, access | No | No | Yes |

Saved entries and messages can't be edited after the fact. Not signed in, or waiting for approval: nothing is visible.
