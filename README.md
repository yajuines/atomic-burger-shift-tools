# Atomic Burger Team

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
Run `roles.sql`, then `rbac.sql`, then `writeups.sql`, after `schema.sql`. All rules are enforced by the database.

| Default permission | Owner | General Manager | Assistant Manager | Shift Manager | Crew |
|---|---|---|---|---|---|
| Stores | Both | Both | Assigned | Assigned | Assigned |
| Record prep | Yes | Yes | Yes | Yes | No |
| See prep entries | All history | All history | All history | Today and yesterday | No |
| Delete prep entries | Yes | Yes | No | No | No |
| Read announcements | Yes | Yes | Yes | Yes | Yes |
| Post announcements | Yes | Yes | No | No | No |
| Send requests and concerns | Yes | Yes | Yes | Yes | Yes |
| Read and answer everyone's messages | Yes | Yes | No | No | No |
| See staff at their stores | Yes | Yes | Yes | No | No |
| Approve, suspend, deactivate staff | Yes | Yes (not Owners or GMs) | No | No | No |
| Change roles, stores, permissions | Yes | Yes (not Owners or GMs) | No | No | No |
| Audit log | Yes | No | No | No | No |

**Job titles:** the top of the app shows each person's role under their name. To show a custom title instead (like "Director of Operations"), run `title.sql` once, then set it in SQL Editor: `update public.profiles set title = 'Director of Operations' where email = 'you@example.com';`. A title is display only and doesn't change anyone's access.

- Owners and GMs can allow or block single permissions for any person they manage (People > Edit > Custom permissions). Nobody can grant a permission they don't have.
- Nobody can change their own access. Only an Owner can create or change Owner and GM accounts.
- Suspending or deactivating someone cuts off everything immediately.
- Every access change and every deleted report is recorded in the audit log, with who did it and when.

## Write-ups
| | Owner / GM | Assistant Manager | Shift Manager | Crew |
|---|---|---|---|---|
| Document performance (note, management only) | Yes | Yes | Yes | No |
| Recommend a write-up (goes to a GM for review) | Yes | Yes | No | No |
| Issue a write-up, approve or reject recommendations | Yes | No | No | No |
| See write-ups | All at their stores | Ones they wrote | Ones they wrote | Their own issued write-ups only |

- People can only write up someone ranked below them who shares a store. Owners can write up anyone except themselves.
- The employee acknowledges an issued write-up and can add a comment. Nothing can be edited after it's saved.
- Every documented, recommended, issued, rejected and acknowledged write-up is recorded in the audit log.

## Phone notifications

Staff get a notification for news at their store, messages, write-ups to review or acknowledge, and (for people who approve staff) new sign-ups. Lock-screen text never includes message text or write-up details.

Setup (once):
1. Run `notify.sql` in the Supabase SQL Editor.
2. In Supabase, open Edge Functions and create a function (this project's is at `functions/v1/clever-handler`; if you make a new one, update that address in notify.sql). Paste in `supabase/functions/notify/index.ts` and deploy. (The "Verify JWT" setting can stay as it is.)

Each person then taps **Turn on notifications** in the app. On iPhone (iOS 16.4 or later), they first add the site to the Home Screen from Safari's Share menu and turn notifications on from the home-screen app.

## Shift reports

Run `reports.sql` in the Supabase SQL Editor (after the files above).

Shift Managers and up submit an end-of-shift report for their stores: summary (required), staffing, guest issues, equipment and inventory, and a handoff (each can be "None"), plus optional photos. Assistant Managers, General Managers and the Owner review them, filtered by store, date and shift. Crew never see reports. Reports can't be edited or deleted; the next manager marks a handoff handled, and that goes in the audit log.

## Review Previous Shift (handoff)

Run `handoff.sql` in the Supabase SQL Editor (after `reports.sql`, `homebase.sql`, `rpduty.sql` and `tasks.sql`).

When a Shift Manager or higher opens the app during their scheduled Homebase shift (from 30 minutes before it starts until it ends),
the first screen is the report from the shift right before theirs at the same store: an AM shift sees the previous night's PM (closing) report,
and a PM shift sees that day's AM report. A shift counts as AM if it starts before 2 PM.
The app doesn't get clock-in events from Homebase (only the schedule), so the schedule is what triggers it.

- Follow-ups come first: the handoff, tasks nobody marked done, equipment and stock problems, prep shortages flagged on that shift's prep entry, and a missing CPK check. Then the previous manager's notes, and **View Full Report**.
- **Mark as Reviewed** saves who reviewed which report and when, then opens Tasks. It shows once per manager per shift. **Review later** hides it until the app is opened again.
- If the previous report wasn't submitted, the screen says so and **Continue to my tasks** lets the manager move on. If that report comes in later during their shift, it shows the next time they open the app.
- Tasks assigned to one named person only appear for people who assign tasks.

**Shift History** (Shift reports tab): every report for the selected store, filtered by shift and a From/To date range, 30 at a time with **Show older reports**. Tap a report to open it. Each report shows who reviewed it at the start of the next shift. People who work at more than one store (the Owner and GMs) switch stores with the buttons above the filters. Everyone else sees only their own stores.

## Work orders

Run `workorders.sql` in the Supabase SQL Editor (after `reports.sql`).

Shift Managers and up send a work order from the Work orders tab, the Shift reports tab, or straight from a shift report (which links the two). Each one gets a number. The Owner and General Managers see one queue for both stores, filter by store, priority, category and status, and post status updates (Submitted, In Progress, Waiting, Resolved) that the store's managers see. Every new request notifies them; urgent ones are flagged.

## Gold Stars

Run `stars.sql` in the Supabase SQL Editor (after `workorders.sql`).

The Owner and General Managers award a star from People, from a shift report, or from a work order (which links the star to it), with a short reason. The person gets a notification and sees it on Home; everyone has My Gold Stars with a monthly total and history. Awarders also see stars across their stores, filtered by store, employee and month. Nobody else sees someone's stars.

## Homebase schedule

Shifts are copied from Homebase every 30 minutes (and whenever someone opens the app).
Homebase stays the place the schedule is made; this app only shows it.

1. In Supabase, Edge Functions > Secrets: add `HOMEBASE_API_KEY` with your Homebase API key. Never put it in this repo.
2. Paste the updated `supabase/functions/notify/index.ts` into the existing function (`clever-handler`) and deploy.
3. Run `homebase.sql` in the SQL Editor.

People are matched by email: staff must use the same email in Homebase and in this app.
Crew see their own shifts; Shift Managers and up see their stores' schedule.

## Assigned tasks

Run `tasks.sql` in the Supabase SQL Editor. Owners, GMs and Assistant Managers get an
"Assign a task" button in Tasks: to one person, a role at a store, or the whole store;
once or repeating; optionally with a required photo. Everyone sees only their own tasks.

## Managers' updates chat

Run `mgrchat.sql` in the Supabase SQL Editor. Messages gets a "Managers · <store>" chat
for each store: Shift Managers and up at that store can read and post; Owners and GMs
see both. Crew never see it.

## Phone numbers

Run `phone.sql` in the Supabase SQL Editor. Sign-up asks for a phone number; existing staff
are asked once on Home (and can change it in More). Shift Managers and Assistant Managers see
their stores' staff list with numbers; Owners and GMs see everyone. Crew can't see others' numbers.

## Forms, surveys and polls

Run `forms.sql` in the Supabase SQL Editor. Owners and GMs send them from More → Forms & polls
to everyone, a store, a role at a store, or chosen people, with an optional deadline
(a reminder goes out about 24 hours before). Staff see only what was sent to them.

**Editing after sending:** run `forms_edit.sql` once (after `forms.sql`). Then open a form under Sent and tap **Edit** to change the title, note, questions, choices, who it goes to or the deadline. Once anyone has answered, existing questions and choices can't be removed or renamed (new ones can be added) and an anonymous survey stays anonymous. Editing doesn't send a new notification.
Anonymous surveys never show who said what.

## Veterans store

If your database was set up before Veterans was added, run `stores.sql` once in the Supabase SQL Editor
(after the other files). To show Veterans shifts from Homebase, put its location ID in step 4 of that file
and run it again.

## Profile photos

Run `avatars.sql` in the Supabase SQL Editor. Everyone sets their own photo from More (tap the circle by
their name). Approved staff see coworkers' photos in People, Working today and chats.

## Personnel files (People & HR)
Run `personnel.sql` once in the Supabase SQL editor, after `rbac.sql`, `writeups.sql`, `attendance.sql`, `perf.sql`,
`training_modules.sql`, `stars.sql`, `positions.sql` and `notify.sql`. Safe to run again.

**More → People & HR → Personnel files** (or **📁 File** on anyone in People) is the digital filing cabinet:
- **Header:** name, role and positions, store(s), employee ID, status, hire date and tenure, birthday and age (flags minors), phone and email.
- **Information checklist:** what's missing for that person. The list shows everyone's progress, with a "Missing items only" filter.
  Default checklist: employee ID, date of birth, phone, home address, emergency contact, hire date, position, store, current pay rate,
  pay verified in the last 90 days, job application, handbook acknowledgment, uniform issued, plus a current minor work certificate
  for anyone under 18 and a separation record for anyone deactivated.
- **Ask for missing info:** pick the items, and the employee gets a notification and a short form on Home with just those items
  (date of birth, phone, address, personal email, emergency contact, or a document photo). They never see the rest of their file.
  What they send goes straight into the file and you're notified.
- **Personal and employment info, emergency contacts, uniform history, separation record:** entered by management.
- **Compensation (confidential):** current hourly rate or salary, full history with effective dates, reasons, who approved and who
  entered each change, and when the rate was last verified. Entries can't be edited; fix mistakes with a "Correction" entry.
  The app has no Toast payroll connection, so rates are entered by hand and marked "Verified in Toast today".
- **Employment documents:** photos, PDFs or Word files up to 10 MB, with optional expiry dates (minor certificates, food safety).
- **Pulled in automatically:** write-ups, attendance points, training modules and station sign-offs, quality checks and
  observations, and Gold Stars.
- **Not stored here (Toast keeps them):** Social Security numbers, tax forms, bank and direct deposit details, pay stubs.

| | Owner | General Manager | Everyone else |
|---|---|---|---|
| Open and edit personnel files | Everyone, every store | Assistant Managers, Shift Managers, Crew and Commissary at Baton Rouge and Prairieville | No |
| See their own file | Yes | No | No (they only see a request's form) |

- A GM's access covers Baton Rouge and Prairieville, or only the one of those ticked on their account. Never Veterans.
- Tied to the role, not a custom permission, so it can't be granted to anyone below GM.
- Documents live in a private storage bucket (`personnel-files`) and open through links that expire after an hour.
- Every change is recorded in the audit log.

### Birthdays and work anniversaries
Run `celebrations.sql` once (after `personnel.sql`). The Owner and GMs see a **Celebrate today / Coming up** card on Home
with birthdays and work anniversaries (1 year and up) for the next 2 weeks, and get one phone notification at about
8 AM Central on the day. It uses the date of birth and hire date in each personnel file, only for active employees whose
file that person can open (GMs: Baton Rouge and Prairieville staff below GM). Feb 29 birthdays count on Feb 28 in other years.

## Invite by email
Run `invites.sql` once in the Supabase SQL editor. Owners and GMs then see **✉️ Invite by email** at the top of People:
enter the email, role and store(s), tap **Create invite**, then **Open email to send** (opens your own mail app with the
message and link filled in) or **Share or copy link** to text it. The person must sign up through that link with that
exact email; they then start with the chosen role and stores, and are approved right away if that box was ticked.
Links expire after 30 days, and you can cancel an invite from the "Waiting to join" list.

## My Performance and Team performance
Run `perf.sql` once in the Supabase SQL editor (after `stores.sql`).
- **More → My performance** (everyone): week or month view with a status for Task follow-through, Quality checks,
  Teamwork & guest service and Training (Getting Started / Needs Attention / On Track / Strong), the activity behind each,
  one next step, Gold Star history, and a **Flag as incorrect** button on each record. Only the person and their managers see it.
- **More → Team performance** (Shift Manager and up, for their stores): People (open someone to log a quality check,
  add a note, sign off training, fix a record), Close-out (verify, needs correction, excuse or hand off a day's tasks),
  Flags (reply Fixed / Keep as is), and Stations (Owner and GM edit the station list per store).
- When awarding a Gold Star, tick **Also share a team shout-out** to post only the name and reason to Home.

## Shift report duty (AM / PM manager)
Run `rpduty.sql` once (after `homebase.sql` and `reports.sql`). From the Homebase schedule, a Shift Manager or higher at a
store is that day's AM manager if their shift starts before 2 PM, and the PM manager if it ends at 8 PM or later.
Only they get "Submit the AM/PM shift report" on their to-do list, and one phone reminder 30 minutes before their shift
ends if that report isn't in yet. Anyone with shift report access can still submit one.

## Announcement reactions and read receipts
Run `anncx.sql` once. Everyone can react (👍 ❤️ 🔥 😂 👀) and sees counts. Opening News marks announcements as read.
The poster and managers who can post at that store see "Seen by X of Y" and tap it for who has and hasn't read it.

## Shift report notifications
Run `rpnotify.sql` once (after `reports.sql`). Owners and General Managers get a phone notification for every shift report.
A report with a handoff also notifies the other managers at that store.

## One store at a time
Shift reports, work orders, Gold Stars, People, News, tasks, schedule, write-ups and the managers' chat show only the store
picked at the top. Company-wide announcements show under every store. Owners and GMs are listed under every store in People.

## Training
Run `training_modules.sql` once (after `perf.sql`). It adds 22 starter modules as drafts, with `[Add store procedure here]`
placeholders. More → Training:
- **My training:** assigned modules, the lesson and knowledge check, and "I'm ready for checkoff".
- **Team / Assign** (Shift Manager and up): assign published modules, record hands-on practice, return with a note, sign off.
- **Modules:** Owners and GMs edit, preview, choose stores and publish. Managers can explore drafts. Assignment reminders are
  off until you turn them on there.
Sign-off of a module linked to a station also clears that station in My Performance.

## Training Academy (academy.sql)
Run `academy.sql` once, after `training_modules.sql` (run it again if you ever re-run `training_modules.sql`). It is safe to
run again and keeps every module, assignment and sign-off. It adds:
- **87 Academy modules as drafts** in 12 FOH phases (Orientation through Final certification) for Baton Rouge and
  Prairieville, with `[Add …]` placeholders. Certification and evaluation modules have a hands-on checklist, so a manager
  approves them. Fill them in and publish from Training → Modules.
- **Training → Academy / Module library / Certifications** for everyone: progress ring, learning path, search and filters,
  and station certifications. Anyone can start a published Academy module for their own store from the library.
- **Team** (Shift Manager and up): a review queue of checkoffs waiting and each person's Academy progress at that store.
  Who sees what is unchanged: crew see only their own records, managers see people below them at their stores, and the
  Owner and GMs see every store.
- **90% to pass** every knowledge check (existing modules below 90% are raised to 90%).
- **Lesson videos**: Owners and GMs upload MP4/MOV/WebM up to 50 MB to the private `training-media` bucket from the module
  editor. Only signed-in, approved staff can play them.
- **Phase and Station certification** fields in the module editor.
- **Reminders on**: the daily 9 AM job reminds crew about training due within 2 days or overdue, and tells managers how
  many checkoffs are waiting. Turn it off in Training → Modules.

## Tasks for the people on the schedule
Run `taskshift.sql` once (after `tasks.sql` and `homebase.sql`). Store-wide and role tasks show, notify and can be marked done
only by people on that day's Homebase schedule at that store. Tasks for a named person stay theirs, and managers who assign
tasks can still mark any task done. If a store has no shifts in the app for that day, tasks show to everyone as before.

## What's new
More → What's new lists every update, newest first. Crew see crew updates; managers and Owners/GMs also see their own.
To add an entry, put a new line at the top of `UPDATES` in `index.html`: `['YYYY-MM-DD','What changed','all'|'mgr'|'admin']`.

## Announcement photos and formatting
Run `annmedia.sql` once. The composer has buttons for **bold**, *italic*, bullet and numbered lists, and Large/Medium text,
plus up to 4 photos. Photos are private: only staff who can see that announcement can open them.

## Head count and positions
Run `positions.sql` once. People shows a head count for each store (active staff; crew, managers, FOH, BOH, Cross-trained).
Anyone with "Manage people" can tag staff at their stores as FOH, BOH or Cross-trained in the person's Edit panel.
Tags don't change what anyone can see or do.

## Private to-do list (todo.sql)
Run `todo.sql` once. Managers and up get a "My to-do" card on Home. Each list is private to the person who wrote it; nobody else, including the Owner, can see it.

## Store calendar (calendar.sql)
Run `calendar.sql` once. Everyone sees their store's events plus company-wide ones under More → Calendar, and Home shows a "Coming up" card. Only the Owner and GMs can add, edit or delete events.

## Task photo fix (taskphoto.sql)
Run `taskphoto.sql` once if completing a task with a photo shows "permission denied for table task_defs".

## Announcement audiences (annaudience.sql)
Run `annaudience.sql` once. Announcements can then go to a location, a role, or both (for example "Baton Rouge crew only" or "All managers"), plus a custom mix. The server enforces it: only the chosen people can read it or get the notification. Owners, GMs and the author always see every announcement.

## Weekly store competition (comp.sql)
Run `comp.sql` once in the Supabase SQL editor. It only needs the basic setup (`schema.sql`, `roles.sql`, `rbac.sql`) and is safe
to run again. It reads tasks, shift reports and CPK walkthroughs if those are set up.

**More → Performance → Store competition.** Baton Rouge vs Prairieville, one week at a time (Wednesday to Tuesday, Central time,
before 4 AM counts as the day before).

| Category | Points | How it's scored |
|---|---|---|
| Ticket times | 30 | 30 × (goal ÷ average ticket time), capped at 30. Goal 6:00 for regular periods, 10:00 for busy; one period for both stores. |
| Sales | 25 | 25 × (sales ÷ sales goal), capped at 25. Each store has its own goal (pre-filled from the last week). |
| Shift execution | 25 | Share of required tasks and AM/PM shift reports done on time. Tasks are on time by their due time (or 4 AM if none); excused and handed-off tasks don't count. AM reports by 5 PM and PM reports by 4 AM by default (change under "How scoring works"). |
| CPK | 20 | Share of observed items marked Meets Standard on the GM's walkthroughs that week (Not Observed left out). If either store has no walkthrough, CPK is left out for both and they're scored out of 80. |

- **Owner and GMs** enter ticket times, optional orders on time, sales and goals, see both stores side by side (missing numbers show as
  Pending), set an optional focus area per store, and publish. Publishing freezes the results, notifies staff at both stores, and is
  recorded in the audit log. "Unpublish" takes a week down to fix it.
- **Shift and Assistant Managers** see their own store's score breakdown, live during the week.
- **Crew** see published weeks only: rankings, the winner and their store's focus area. Home shows the latest result.
- Only totals of CPK items are used. Individual walkthroughs, notes and who ran the shift stay private.
- Every published week is kept under Past weeks.

## Owner Home: the command center
The Owner's Home covers Baton Rouge and Prairieville on one screen: what needs the Owner, what each manager owns, staffing,
projects and issues, and weekly results against goals. Items from Veterans still appear under **Needs you**. It reads the
existing tables, so there is no SQL file to run. Everyone else keeps their own Home.

- **Labels:** *Urgent* = marked urgent or already late. *Due today*, *Due this week* = the next 7 days. *Future improvement* = the rest.
- **Projects** are the open follow-ups in the Weekly review. More than 3 at a store (`CC_MAX`) shows a reminder; it blocks nothing.
- **Who owns it:** the person or role assigned. Store-wide items (handoffs, attendance alerts, CPK, sign-offs) go to the store's lead: a GM who has only that store, otherwise its Assistant Manager.

The menu is `MORE_GROUPS` in `index.html`: four areas, then schedule, setup and settings. Access still comes from each page's own permission.

## Weekly profit and team skills (command.html, Owner only)
`command.html` is one screen across all stores: what needs the Owner, each store's day, weekly profit after labor and ordering,
to-dos, upcoming events and recent activity. Open it from **Growth & Development → Weekly profit & team skills** or at `/command.html`, with the same login.
Run `command.sql` once in the Supabase SQL Editor (after `rbac.sql` and `stores.sql`) to turn on weekly profit and team skills.
Team skills lists active staff, what each person should learn next, who can teach it, and new hire steps. It is separate from the station sign-offs in Team performance.
Only an active Owner can read or change the profit numbers and team skills. The rest of the page reads the existing tables under their existing rules.

## Weekly Operations Review (Owner and General Managers)
`review.html` and `review.js` cover Baton Rouge and Prairieville, Wednesday to Tuesday. Open it from **More → Weekly Operations Review**.
Run `review.sql` once in the Supabase SQL Editor, after the other files. Every Wednesday it creates a review for each store for the week that just ended.
- Attendance, training, daily checklists, shift reports, work orders, CPK and the schedule come from the app. Sales and labor start from the
  Command Center's weekly profit when they're there. Everything else is typed in or imported from a Toast, HME or Homebase CSV.
- The database lets in only an Owner or GM with the `opsreview.manage` permission. Block that permission under People to keep one GM out.
- Assistant and Shift Managers see only the corrective actions assigned to them.
- Notifications: ready on Wednesday, unfinished on Thursday, Friday and Monday, and overdue corrective actions each morning.
- The app keeps 7 days of past shifts, so schedule numbers are saved with each review when it's created.

## Closed days (holidays.sql)
Run `holidays.sql` once, after the other files, and again if you ever re-run one of the task, report, competition, commissary,
handoff, motivation or training files. A store is closed on a business day (4 AM to 4 AM) when:
- it's **Thanksgiving Day, Christmas Day or New Year's Day** (every store, every year), or
- **nobody is on that store's Homebase schedule** that day, not even an open shift. This only counts when Homebase synced in the
  last 3 hours and the store has shifts in the week before and the week after, so an unposted schedule never hides tasks.

On a closed day no tasks or shift reports are due, reminders about them stay off, and the day is left out of My Performance and the
store competition. Nothing is deleted: repeating tasks return the next open day, unfinished one-time tasks move to it, and Review
Previous Shift looks back to the last open day. Commissary tasks follow the three holidays only. Notifications a person sends
(news, messages, work orders) still go out, and shifts still come from Homebase as they are there.

## Checklists, alerts, morning brief and Setup (accountability.sql)
Run `accountability.sql` once, **last**, after every other file. Run it again after re-running any other file; the list it prints at the
end should say `ready` on every row. Running it turns nothing on. The Owner switches each part on in **More → Setup**:
- **Checklists and alerts**, one store at a time. Opening, mid-shift and closing lines, each with one owner. A line nobody was given
  belongs to the manager in charge, who comes from the Homebase schedule (AM: first manager in, before 2 PM. PM: last manager out, 8 PM or
  later) and can be changed for the day. Due from 4 AM up to 4 PM is the AM manager's; later is the PM manager's.
- **Critical lines** (temperatures, cash, shake machine, lock-up) need a second person. Nobody can check their own work. A reading
  outside its range needs a note and tells the manager in charge right away.
- **Alerts**, every 5 minutes, for checklist lines and assigned tasks that have a time. Normal: owner 15 minutes before, manager in
  charge at 15 minutes late, store lead at 1 hour, director in the morning brief. Critical: manager right away, store lead at 30 minutes, director at 1 hour.
  The store lead is its Assistant Manager, or a GM who has only that store.
- **Morning brief** at 8 AM Central, covering both stores. AM shift reports are late after 5 PM, PM reports after 4 AM.
- **Pattern** shows what keeps getting missed over 14 days. It never creates a write-up.
- **Team members report problems**: crew can send a work order and see only their own.
- **GMs see only their own stores**: uses the stores ticked on each GM. Off means GMs see every store, as before.

GMs change the lists under Checklists → Edit lists. A line repeats weekly on its days, or every 1, 3, 6 or 12 months on one weekday of
that month's first to fourth week. If the store is closed that day, a monthly line is skipped until its next turn. Cash counts show only to managers and the person who counted. Veterans isn't included.
Every read and write goes through the `acct_*` functions; the tables themselves are closed.
