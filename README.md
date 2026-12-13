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
- Not signed in, or waiting for approval: nothing.
- Approved crew: record prep, read all prep entries and photos for both stores.
- Managers: everything crew can do, plus approve or remove people and make other managers.
- Nobody can edit a saved entry. Only managers can delete one, from the Supabase dashboard.
