import { accessOf, supabaseAdmin, userFromRequest } from "@/lib/supabase-admin";

// Site admin only: numbers for the Tracker tab (new users, logins, visitors, pages, activity), last 30 days, India time
const DAYS = 30;
const IST_MS = 330 * 60_000;
const PAGE = 1000;

// "YYYY-MM-DD" of a moment, in India time
function istDay(value: string | number | Date) {
  return new Date(new Date(value).getTime() + IST_MS).toISOString().slice(0, 10);
}

function lastDays(n: number) {
  const out: string[] = [];
  for (let i = n - 1; i >= 0; i--) out.push(istDay(Date.now() - i * 86_400_000));
  return out;
}

type Admin = ReturnType<typeof supabaseAdmin>;
type Page<T> = { data: T[] | null; error: { message: string; code?: string } | null };

// PostgREST returns at most 1000 rows per request, so read in pages
async function readAll<T>(fetchPage: (from: number, to: number) => PromiseLike<Page<T>>) {
  const rows: T[] = [];
  for (let from = 0; from < 200_000; from += PAGE) {
    const { data, error } = await fetchPage(from, from + PAGE - 1);
    if (error) return { rows, error };
    rows.push(...(data ?? []));
    if (!data || data.length < PAGE) break;
  }
  return { rows, error: null };
}

async function createdSince(admin: Admin, table: string, column: string, since: string) {
  const { rows } = await readAll<Record<string, string>>((from, to) =>
    admin.from(table).select(column).gte(column, since).order(column).range(from, to) as unknown as PromiseLike<Page<Record<string, string>>>,
  );
  const perDay = new Map<string, number>();
  for (const r of rows) perDay.set(istDay(r[column]), (perDay.get(istDay(r[column])) ?? 0) + 1);
  return perDay;
}

type Visit = { day: string; visitor_id: string; user_id: string | null; pages: number; device: string | null; referrer: string | null };

export async function GET(req: Request) {
  const user = await userFromRequest(req);
  if (!user) return Response.json({ error: "Please log in again" }, { status: 401 });
  if (!(await accessOf(user.id)).isAdmin) return Response.json({ error: "Admins only" }, { status: 403 });

  const admin = supabaseAdmin();
  const days = lastDays(DAYS);
  const since = new Date(new Date(`${days[0]}T00:00:00Z`).getTime() - IST_MS).toISOString();
  const today = days[days.length - 1];
  const now = Date.now();

  // Accounts: role from profiles, last login from Supabase Auth
  const profiles = await readAll<{ id: string; role: string; created_at: string }>((from, to) =>
    admin.from("profiles").select("id, role, created_at").order("created_at").range(from, to),
  );
  if (profiles.error) return Response.json({ error: profiles.error.message }, { status: 500 });
  const lastLogin = new Map<string, string | null>();
  for (let page = 1; page < 200; page++) {
    const { data, error } = await admin.auth.admin.listUsers({ page, perPage: PAGE });
    if (error) return Response.json({ error: error.message }, { status: 500 });
    for (const u of data.users) lastLogin.set(u.id, u.last_sign_in_at ?? null);
    if (data.users.length < PAGE) break;
  }

  const roles = ["organiser", "owner", "player"] as const;
  const byRole = Object.fromEntries(roles.map((r) => [r, 0])) as Record<(typeof roles)[number], number>;
  const signups = new Map<string, Record<string, number>>();
  const loggedIn = { day: 0, week: 0, month: 0 };
  for (const p of profiles.rows) {
    if (p.role in byRole) byRole[p.role as keyof typeof byRole]++;
    const d = istDay(p.created_at);
    if (d >= days[0]) {
      const row = signups.get(d) ?? {};
      row[p.role] = (row[p.role] ?? 0) + 1;
      signups.set(d, row);
    }
    const last = lastLogin.get(p.id);
    if (last) {
      const age = now - new Date(last).getTime();
      if (age < 86_400_000) loggedIn.day++;
      if (age < 7 * 86_400_000) loggedIn.week++;
      if (age < 30 * 86_400_000) loggedIn.month++;
    }
  }

  // What people did, from data the site already keeps
  const [tournaments, players, bids, balls] = await Promise.all([
    createdSince(admin, "tournaments", "created_at", since),
    createdSince(admin, "players", "created_at", since),
    createdSince(admin, "bids", "created_at", since),
    createdSince(admin, "scoring_actions", "created_at", since),
  ]);

  // Visitors (needs migration 026; until then the tab says so)
  const visits = await readAll<Visit>((from, to) =>
    admin
      .from("site_visits")
      .select("day, visitor_id, user_id, pages, device, referrer")
      .gte("day", days[0])
      .order("day")
      .order("visitor_id")
      .range(from, to),
  );
  let tracking = null;
  if (!visits.error) {
    const pages = await readAll<{ page: string; views: number }>((from, to) =>
      admin.from("page_views_daily").select("page, views").gte("day", days[0]).order("day").order("page").range(from, to),
    );
    const { data: firstEver } = await admin.from("site_visits").select("day").order("day").limit(1).maybeSingle<{ day: string }>();

    const perDay = new Map<string, { visitors: number; users: Set<string>; pages: number }>();
    const device = { mobile: 0, desktop: 0 };
    const referrers = new Map<string, number>();
    const week = new Set<string>();
    const month = new Set<string>();
    const weekUsers = new Set<string>();
    const monthUsers = new Set<string>();
    const weekStart = days[days.length - 7];
    for (const v of visits.rows) {
      const row = perDay.get(v.day) ?? { visitors: 0, users: new Set<string>(), pages: 0 };
      row.visitors++;
      row.pages += v.pages;
      if (v.user_id) row.users.add(v.user_id);
      perDay.set(v.day, row);
      month.add(v.visitor_id);
      if (v.user_id) monthUsers.add(v.user_id);
      if (v.day >= weekStart) {
        week.add(v.visitor_id);
        if (v.user_id) weekUsers.add(v.user_id);
      }
      if (v.device === "mobile" || v.device === "desktop") device[v.device]++;
      if (v.referrer) referrers.set(v.referrer, (referrers.get(v.referrer) ?? 0) + 1);
    }
    const pageTotals = new Map<string, number>();
    for (const p of pages.rows) pageTotals.set(p.page, (pageTotals.get(p.page) ?? 0) + p.views);
    const top = (m: Map<string, number>, n: number) =>
      [...m.entries()]
        .sort((a, b) => b[1] - a[1])
        .slice(0, n)
        .map(([name, count]) => ({ name, count }));

    tracking = {
      since: firstEver?.day ?? null,
      visitors: { week: week.size, month: month.size },
      signedIn: { week: weekUsers.size, month: monthUsers.size },
      device,
      topPages: top(pageTotals, 12),
      topReferrers: top(referrers, 8),
      days: days.map((d) => {
        const r = perDay.get(d);
        return { day: d, visitors: r?.visitors ?? 0, signedIn: r?.users.size ?? 0, pages: r?.pages ?? 0 };
      }),
    };
  }

  return Response.json({
    today,
    users: {
      total: profiles.rows.length,
      byRole,
      loggedIn,
      newToday: days.slice(-1).reduce((s, d) => s + Object.values(signups.get(d) ?? {}).reduce((a, b) => a + b, 0), 0),
      newWeek: days.slice(-7).reduce((s, d) => s + Object.values(signups.get(d) ?? {}).reduce((a, b) => a + b, 0), 0),
      newMonth: days.reduce((s, d) => s + Object.values(signups.get(d) ?? {}).reduce((a, b) => a + b, 0), 0),
    },
    days: days.map((d) => ({
      day: d,
      organiser: signups.get(d)?.organiser ?? 0,
      owner: signups.get(d)?.owner ?? 0,
      player: signups.get(d)?.player ?? 0,
      tournaments: tournaments.get(d) ?? 0,
      players: players.get(d) ?? 0,
      bids: bids.get(d) ?? 0,
      balls: balls.get(d) ?? 0,
    })),
    tracking,
  });
}
