# Say It Here: anonymous vent wall

Anyone can post what's weighing on them, everyone can read it, and anyone can reply. Nobody can tell who anyone is.
by Raheem (sncrly.devs)

**Files**
- `index.html`: the whole site (one file, no build step)
- `schema.sql`: the database: tables, privacy rules, posting/reporting functions, filter

If you open `index.html` before adding keys, it runs in **preview mode** with sample posts. Use that to show people the design.

---

## Setup (about 10 minutes, free)

1. **Create a project** at [supabase.com](https://supabase.com) (the free tier is fine).
2. **Run the schema:** go to *SQL Editor → New query*, paste all of `schema.sql`, and click **Run**. It's safe to run again later.
3. **Turn on anonymous sign-ins:** go to *Authentication → Sign In / Providers* and enable **Allow anonymous sign-ins**.
   This gives each browser a random, nameless session. There's no email or phone, so it can't identify anyone.
4. **Turn on live updates:** go to *Database → Publications → supabase_realtime* and check that `vents` and `replies` are on. The schema tries to do this for you.
5. **Paste your keys:** go to *Project Settings → API Keys* and copy the **Project URL** and the **publishable** key (`sb_publishable_...`) into the top of the script in `index.html`:
   ```js
   const SUPABASE_URL = "https://xxxx.supabase.co";
   const SUPABASE_KEY = "sb_publishable_...";
   ```
   The publishable key is meant to be public. The database rules are what protect the data.
   Never put a secret key (`sb_secret_...`) in the page.
6. **Host it.** It's a single static file, so any of these work:
   - **Netlify Drop:** drag the folder onto app.netlify.com/drop
   - **GitHub Pages:** push to a repo, then *Settings → Pages*
   - **Vercel** or **Cloudflare Pages:** import the repo

**Recommended before going public:** turn on CAPTCHA (Cloudflare Turnstile) under *Authentication → Attack Protection*. It stops bots from creating sessions in bulk. If you do, the `signInAnonymously` call needs a `captchaToken` option.

---

## How privacy works

- The public tables (`vents`, `replies`) have **no author column**. What visitors and the live feed can read never contains a user ID.
- Who wrote what is kept in `private.authors`. The API can't reach that table; only the database's own functions read it. That's how it knows someone is the "original poster" or that they're posting too fast.
- Names are random. A person keeps one name inside a thread, so conversations make sense, and gets a different name everywhere else.
- **Be honest with your users:** you, as the database admin, can see that two posts came from the same anonymous session. Supabase's logs also record request IPs. Nobody else can. The page wording reflects this.

## Built-in safety

| What | How it works | Change it |
|---|---|---|
| Rate limit | 3 posts and 12 replies per 10 minutes per session | `update private.settings set value = 5 where key = 'vents_per_10min';` |
| Abuse filter | Replies containing a blocked phrase are held for review, not shown | `insert into private.blocked_terms values ('your phrase');` |
| Reports | 3 reports from different people hide a post or reply automatically | `update private.settings set value = 5 where key = 'reports_to_hide';` |
| Crisis note | If a post mentions suicide or self-harm, or someone reports "someone may be in danger", the poster/reporter sees a gentle card linking to findahelpline.com | `RISK` regex in `index.html` |

Venting is allowed to be angry and sweary. The starter filter only targets phrases aimed at hurting someone (for example "kys", "kill yourself").

---

## Moderating (run in the SQL Editor)

**See what's waiting for review:**
```sql
select q.id, q.kind, q.reason, q.created_at,
       coalesce(v.body, r.body) as text,
       (select count(*) from private.reports p where p.item_id = q.item_id) as reports
from private.mod_queue q
left join public.vents v   on q.kind = 'vent'  and v.id = q.item_id
left join public.replies r on q.kind = 'reply' and r.id = q.item_id
where not q.resolved
order by q.created_at desc;
```

**It's fine, put it back** (use the `id` number from the queue):
```sql
select private.restore(1);
```

**Delete a post or reply for good** (use its uuid; deleting a post removes its replies too):
```sql
select private.remove('the-post-or-reply-uuid');
```

**Ban whoever wrote it** (bans that anonymous session without revealing who it is):
```sql
select private.ban_author('the-post-or-reply-uuid', 'harassment');
```

**Find a post by its text:**
```sql
select id, alias, body, created_at from public.vents where body ilike '%some words%';
```
