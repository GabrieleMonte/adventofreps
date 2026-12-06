# Athletic Challenge Website Plan

Advent of Reps is a small website for a daily athletic challenge among friends, a fitness take on the advent calendar. People sign up with their email, commit to a daily target, check in each day, and are knocked out for good the first day they miss. The challenge runs from Monday, December 7 through Thursday, December 31, 2026: 25 days, all measured in Central Time.

## Challenge rules

- Three activities are on offer: running, push-ups and sit-ups.
- Daily minimums are 2 miles of running, 50 push-ups and 100 sit-ups.
- A participant must commit to at least one activity and may commit to two or all three.
- Each chosen activity can be raised above its minimum at sign-up (for example 5 miles, 300 push-ups, 200 sit-ups).
- A day counts only if the participant logs completion before midnight Central Time.
- Missing a single day eliminates the participant permanently.
- Everyone can see who is still standing.

Check-in is purely on the honor system: one tap on "I did it", with no proof required.

Sign-up closes at midnight Central Time at the end of Monday, December 7. Anyone who joins during December 7 must still complete and log that day.

A participant can change their commitment at any time during the challenge, up or down, as long as every chosen activity stays at or above its minimum and at least one activity remains selected. A change takes effect the following day, so the current day is always judged on the commitment it started with.

There is no prize and no forfeit: the challenge is for fun among friends.

## Pages

### 1. Sign-up page

This is the link shared with friends.

- Email address field (required, validated, one sign-up per email).
- Display name field, so the leaderboard does not show email addresses.
- Three activity cards, each with an on/off toggle and a slider:
  - Running: starts at 2 miles, in 0.5 mile steps, up to 10 miles.
  - Push-ups: starts at 50, in steps of 10, up to 500.
  - Sit-ups: starts at 100, in steps of 10, up to 500.
- The submit button stays disabled until at least one activity is switched on.
- A short summary before submitting: "You are committing to 3 miles and 100 push-ups every day until December 31."
- After submitting: a confirmation screen and a welcome email containing the participant's personal check-in link.

### 2. Check-in page

- Reached through a personal link in every email (a unique secret token per participant), so nobody needs a password.
- Shows today's commitment and one large "I did it" button.
- After checking in: a celebration screen, the participant's current streak, and a link to the leaderboard.
- If the participant is already eliminated, the page says so and still links to the leaderboard.

Optional photo: next to the "I did it" button sits a large, clearly visible "Add a selfie or photo" button that opens the phone's camera or photo library. It is never required, and a check-in without a photo counts in full. A short note by the button says that photos are visible to everyone on the leaderboard.

Change commitment: a "Change my commitment" link on the check-in page opens the same sliders as sign-up, with the same minimums.

### 3. Leaderboard page

- Public page, linked from the home page and from every email.
- "Still standing" section: name, commitment, current streak, and whether today is already logged.
- "Knocked out" section: name and the day they fell.
- A header showing the day number ("Day 9 of 25") and how many athletes remain.

Photos: every selfie or photo added at check-in is public. Each athlete's row shows today's photo as a thumbnail, and a photo wall below the standings shows all photos by day, newest first, with the athlete's name and day number.

### 4. Rules page

A public page that states the rules of the challenge in plain words, linked from the sign-up page, the check-in page, the leaderboard and every email.

- Dates: December 7 to December 31, 2026, every day, in Central Time.
- Activities and minimums: 2 miles of running, 50 push-ups, 100 sit-ups, with at least one chosen.
- Sign-up deadline: midnight Central Time at the end of December 7.
- Daily deadline: log the day before midnight Central Time.
- Elimination: one missed day and the athlete is out for good.
- Honor system: no proof is needed, and a photo is optional and public.
- Changing a commitment: allowed at any time, never below the minimums, effective the next day.
- Emails: a morning email at 7:00 AM and a last call at 11:00 PM for anyone who has not logged.
- No prize and no forfeit: it is for fun among friends.

The sign-up page shows a short version of these rules and a link to this page beside the submit button.

## Emails

### Morning email (every day at 7:00 AM Central)

- Sent to every participant who is still in the challenge.
- Tone: funny, entertaining and motivating, and different every day.
- Includes a new GIF each day.
- Shows the participant's own commitment, the day number, and how many people are still standing.
- Has one large button linking to the personal check-in page.

Two ways to produce the daily content:

- Pre-written: write 25 short emails and pick 25 GIFs in advance, stored in a table keyed by date. Most reliable, and the humour can be tuned to the group.
- Generated: each morning, call an AI model for the text and a GIF service such as Giphy or Tenor for a fresh GIF. Less work up front, but less predictable.

Decision: generated. Each morning the scheduled job calls the Claude API to write that day's email and picks a fresh GIF. A few pre-written emails serve as a fallback if the call fails.

### Last-call email (every day at 11:00 PM Central)

- Sent only to participants who are still in the challenge and have not logged today.
- Clear message: one hour left, log now or you are out.
- Same check-in button.

### Other emails

- Welcome email at sign-up with the rules and the personal link.
- Optional elimination email the morning after a missed day.
- Optional finisher email on January 1 for everyone who survived.

## Design

- Modern, bold and sporty: a dark background, one bright accent colour, large type and generous spacing.
- Custom illustrations or icons for the three activities.
- Smooth slider interactions, with the numbers animating as they change.
- A small celebration animation (confetti or similar) on check-in.
- Mobile first, since most people will check in from their phone.
- Emails styled to match the site, with the GIF near the top.

### Typography and text (from the GM plotting style)

The site borrows its fonts and text conventions from Gabriele's GM plotting style skill (the `mine.mplstyle` sheet), and leaves the rest of that style aside.

- Font: Computer Modern Roman serif throughout, the same face as the paper figures. On the web this is loaded as a Computer Modern or Latin Modern Roman web font, with Georgia as the fallback.
- Size hierarchy: the style sheet's proportions of 10.5 for body and labels, 8.5 for secondary text and 7.5 for captions, scaled up for screens (for example 21, 17 and 15 pixels).
- Numbers and units set the way LaTeX would set them: miles, counts and streaks in the serif face, with units written out.
- Thin, precise lines: hairline borders and dividers, echoing the 0.55 point axes and 1.3 point lines.
- No boxes around labels or legends, matching the frameless legends of the style sheet.
- Golden-ratio proportions (1.618) for cards, panels and any chart.
- Any chart on the leaderboard, such as a curve of athletes remaining per day, follows the full plotting style: inward ticks on all sides, minor ticks, and the tab and cividis colours.
- Emails: most mail apps do not load web fonts, so emails fall back to Georgia or another serif while keeping the same sizes and spacing.

### Writing style

All text on the site and in the emails is concise, crystal clear and well organised, with no pompous or lengthy language.

- Short sentences and plain words, one idea per line.
- Clear headings and short lists instead of long paragraphs.
- Each rule fits on one line, and the whole rules page reads in under a minute.
- Buttons and labels say exactly what they do, in two or three words.
- The morning email keeps its personality: funny, motivating and built around a new GIF each day, in a few punchy lines followed by the day's target and the button.

## How it works behind the scenes

### Data

- Participants: email, display name, secret token, miles, push-ups, sit-ups, status (active or eliminated), elimination date, sign-up time.
- Check-ins: participant, date (Central Time), time logged, optional photo. One per participant per day.
- Daily content: date, subject line, email text, GIF address.

### Scheduled jobs

Central Time is on standard time for the whole challenge, which is 6 hours behind UTC, and there is no clock change in this window.

- Morning email: 7:00 AM Central, which is 13:00 UTC.
- Last-call email: 11:00 PM Central, which is 05:00 UTC the next day.
- Elimination sweep: just after midnight Central, which is 06:00 UTC. Marks every active participant with no check-in for the day that just ended as eliminated.

GitHub Actions schedules are written in UTC and can start several minutes late. The elimination sweep therefore judges each day by the check-in timestamps, not by the moment the job runs, and the last-call job is scheduled a few minutes ahead of 05:00 UTC.

### Suggested tools

- Website and hosting: a static site on GitHub Pages, published from the project's GitHub repository.
- Database and photo storage: Supabase (Postgres and Storage).
- Email sending: Resend, with a verified sending domain so messages do not land in spam.
- Scheduling: GitHub Actions scheduled workflows, which run the three daily jobs.
- GIFs: Giphy or Tenor.

GitHub Pages serves static pages only, so it cannot store data or send email by itself. The pages talk to Supabase directly from the browser, with database rules limiting what each visitor can read and write. The scheduled jobs write the morning email with the Claude API and send all email through Resend.

### Accounts and keys to set up before building

- A GitHub repository with GitHub Pages and GitHub Actions enabled.
- A Supabase project, for the database and photo storage.
- A Resend account with a verified sending domain.
- A Claude API key, for writing the morning emails.
- A Giphy or Tenor key, for the daily GIF.

All secret keys live in GitHub Actions secrets and never in the site's code. Only Supabase's public key appears in the pages.

## Build order

The challenge starts tomorrow, so the order matters.

1. Database tables and the sign-up page, so the link can be shared today.
2. Welcome email and the personal check-in page.
3. Morning email, last-call email and the elimination sweep.
4. Leaderboard page.
5. Visual polish, animations and the full set of 25 daily emails.

If time is short, steps 1 to 3 are the minimum for day one. The leaderboard and polish can follow within the first day or two.

## Open questions

None remain. The leaderboard shows each athlete's exact targets alongside their name and streak.
