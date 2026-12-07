"use client";

import { useCallback, useEffect, useState } from "react";
import { Activity, Eye, Info, Monitor, RefreshCw, Smartphone, UserPlus, Users } from "lucide-react";
import { Button, Card, PageLoader, cn } from "@/components/ui";
import { authHeader } from "@/lib/supabase";

type Day = { day: string; organiser: number; owner: number; player: number; tournaments: number; players: number; bids: number; balls: number };
type VisitDay = { day: string; visitors: number; signedIn: number; pages: number };
type Ranked = { name: string; count: number };
type Stats = {
  today: string;
  users: {
    total: number;
    byRole: { organiser: number; owner: number; player: number };
    loggedIn: { day: number; week: number; month: number };
    newToday: number;
    newWeek: number;
    newMonth: number;
  };
  days: Day[];
  tracking: null | {
    since: string | null;
    visitors: { week: number; month: number };
    signedIn: { week: number; month: number };
    device: { mobile: number; desktop: number };
    topPages: Ranked[];
    topReferrers: Ranked[];
    days: VisitDay[];
  };
};

const PAGE_NAMES: Record<string, string> = {
  "/": "Home page",
  "/demo": "Demo",
  "/guides": "Guides",
  "/contact": "Contact",
  "/signup": "Sign up",
  "/login": "Log in",
  "/dashboard": "Organiser dashboard",
  "/admin": "Admin",
  "/owner": "Team owner home",
  "/my": "Player: My CricMitra",
  "/t/[id]": "Tournament (organiser)",
  "/t/[id]/auction": "Run auction (organiser)",
  "/t/[id]/fixtures": "Fixtures (organiser)",
  "/live/[id]": "Auction big screen",
  "/bid/[id]": "Owner bidding",
  "/match/[id]": "Match scorecard",
  "/match/[id]/screen": "Match big screen",
  "/score/[id]": "Scorer",
  "/register/[id]": "Player registration form",
  "/join/[id]": "Join link",
  "/player/[id]": "Player profile",
  "/fixtures/[id]": "Public fixtures",
  "/squads/[id]": "Public squads",
};

function shortDate(day: string) {
  return new Date(`${day}T00:00:00`).toLocaleDateString("en-IN", { day: "numeric", month: "short" });
}

const sum = (xs: number[]) => xs.reduce((a, b) => a + b, 0);

function Tile({ label, value, sub, icon: Icon }: { label: string; value: number | string; sub?: string; icon: typeof Users }) {
  return (
    <Card className="p-4">
      <Icon className="size-5 text-slate-400" />
      <p className="mt-2 text-2xl font-bold tabular-nums text-slate-900">{value}</p>
      <p className="text-xs text-slate-500">{label}</p>
      {sub && <p className="mt-1 text-xs text-slate-400">{sub}</p>}
    </Card>
  );
}

// One series, one bar per day; hover (or tap) a bar for the exact number
function DailyBars({ title, note, points }: { title: string; note?: string; points: { day: string; value: number }[] }) {
  const [hover, setHover] = useState<number | null>(null);
  const max = Math.max(1, ...points.map((p) => p.value));
  const total = sum(points.map((p) => p.value));
  const shown = hover === null ? null : points[hover];
  return (
    <Card className="p-4">
      <div className="flex items-baseline justify-between gap-2">
        <h3 className="text-sm font-semibold text-slate-800">{title}</h3>
        <p className="text-xs whitespace-nowrap text-slate-500 tabular-nums">
          {shown ? (
            <>
              {shortDate(shown.day)}: <span className="font-semibold text-slate-900">{shown.value}</span>
            </>
          ) : (
            <>
              30 days: <span className="font-semibold text-slate-900">{total}</span>
            </>
          )}
        </p>
      </div>
      {note && <p className="text-xs text-slate-400">{note}</p>}
      <div className="relative mt-2 flex h-32 items-end gap-0.5 border-b border-slate-200 pt-4" role="img" aria-label={`${title}, last 30 days, total ${total}`} onMouseLeave={() => setHover(null)}>
        <span className="absolute top-0 right-0 text-[10px] leading-none text-slate-400 tabular-nums">max {max}</span>
        {points.map((p, i) => (
          <button
            key={p.day}
            type="button"
            className="flex h-full flex-1 items-end"
            onMouseEnter={() => setHover(i)}
            onFocus={() => setHover(i)}
            onClick={() => setHover(i)}
            aria-label={`${shortDate(p.day)}: ${p.value}`}
          >
            <span
              className={cn("w-full rounded-t-[4px] transition-colors", hover === i ? "bg-emerald-800" : "bg-emerald-600")}
              style={{ height: p.value ? `${Math.max(3, (p.value / max) * 100)}%` : 0 }}
            />
          </button>
        ))}
      </div>
      <div className="mt-1 flex justify-between text-[10px] text-slate-400">
        <span>{shortDate(points[0].day)}</span>
        <span>Today</span>
      </div>
      <details className="mt-2 text-xs text-slate-500">
        <summary className="cursor-pointer select-none hover:text-slate-700">Show numbers</summary>
        <table className="mt-2 w-full tabular-nums">
          <tbody>
            {[...points].reverse().map((p) => (
              <tr key={p.day} className="border-t border-slate-100">
                <td className="py-0.5">{shortDate(p.day)}</td>
                <td className="py-0.5 text-right text-slate-800">{p.value}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </details>
    </Card>
  );
}

function RankedList({ title, rows, name = (s) => s, empty }: { title: string; rows: Ranked[]; name?: (s: string) => string; empty: string }) {
  const max = Math.max(1, ...rows.map((r) => r.count));
  return (
    <Card className="p-4">
      <h3 className="mb-3 text-sm font-semibold text-slate-800">{title}</h3>
      {rows.length === 0 && <p className="text-xs text-slate-400">{empty}</p>}
      <ul className="space-y-2">
        {rows.map((r) => (
          <li key={r.name} className="text-sm">
            <div className="flex justify-between gap-2">
              <span className="truncate text-slate-700" title={r.name}>
                {name(r.name)}
              </span>
              <span className="tabular-nums text-slate-900">{r.count}</span>
            </div>
            <div className="mt-1 h-1.5 rounded-full bg-slate-100">
              <div className="h-1.5 rounded-full bg-emerald-600" style={{ width: `${(r.count / max) * 100}%` }} />
            </div>
          </li>
        ))}
      </ul>
    </Card>
  );
}

async function fetchStats(): Promise<Stats | Error> {
  try {
    const res = await fetch("/api/admin/stats", { headers: await authHeader(), cache: "no-store" });
    const body = await res.json().catch(() => ({}));
    return res.ok ? (body as Stats) : new Error(body.error ?? "Could not load the tracker");
  } catch {
    return new Error("Could not load the tracker. Check the connection.");
  }
}

export function TrackerTab() {
  const [stats, setStats] = useState<Stats | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);

  const apply = useCallback((result: Stats | Error) => {
    if (result instanceof Error) setError(result.message);
    else {
      setStats(result);
      setError(null);
    }
  }, []);

  useEffect(() => {
    fetchStats().then(apply);
  }, [apply]);

  async function load() {
    setLoading(true);
    apply(await fetchStats());
    setLoading(false);
  }

  if (!stats)
    return error ? (
      <Card className="p-6 text-center text-sm text-rose-600">
        {error}{" "}
        <button onClick={load} className="underline">
          Try again
        </button>
      </Card>
    ) : (
      <PageLoader />
    );

  const { users, days, tracking } = stats;
  const todayVisits = tracking?.days[tracking.days.length - 1];
  const series = (pick: (d: Day) => number) => days.map((d) => ({ day: d.day, value: pick(d) }));
  const deviceTotal = tracking ? tracking.device.mobile + tracking.device.desktop : 0;

  return (
    <div className="space-y-6">
      <div className="flex items-center justify-between gap-3">
        <p className="text-sm text-slate-500">Last 30 days, India time. Days run midnight to midnight.</p>
        <Button variant="secondary" size="sm" onClick={load} loading={loading}>
          <RefreshCw className="size-4" /> Refresh
        </Button>
      </div>

      {!tracking && (
        <div className="flex gap-3 rounded-xl border border-amber-200 bg-amber-50 p-4 text-sm text-amber-900">
          <Info className="mt-0.5 size-4 shrink-0" />
          <p>
            Visitor counting is not switched on yet. Run <code className="font-mono">supabase/migrations/026_site_activity.sql</code> in the
            Supabase SQL Editor; visitors are counted from then on. New users, logins and activity below already work.
          </p>
        </div>
      )}

      <section>
        <h2 className="mb-3 text-sm font-semibold tracking-wide text-slate-500 uppercase">Today</h2>
        <div className="grid grid-cols-2 gap-3 lg:grid-cols-4">
          <Tile icon={Eye} label="Visitors today" value={tracking ? (todayVisits?.visitors ?? 0) : "-"} sub="different phones / browsers" />
          <Tile icon={Activity} label="Active users today" value={tracking ? (todayVisits?.signedIn ?? 0) : "-"} sub="logged-in accounts that opened the site" />
          <Tile icon={UserPlus} label="New accounts today" value={users.newToday} />
          <Tile icon={Users} label="Logged in, last 24 hours" value={users.loggedIn.day} sub="fresh logins only" />
        </div>
      </section>

      <section>
        <h2 className="mb-3 text-sm font-semibold tracking-wide text-slate-500 uppercase">Users</h2>
        <div className="grid grid-cols-2 gap-3 lg:grid-cols-4">
          <Tile
            icon={Users}
            label="Total accounts"
            value={users.total}
            sub={`${users.byRole.organiser} organisers · ${users.byRole.owner} team owners · ${users.byRole.player} players`}
          />
          <Tile icon={UserPlus} label="New accounts" value={users.newWeek} sub={`last 7 days · ${users.newMonth} in 30 days`} />
          <Tile
            icon={Activity}
            label="Active users, last 7 days"
            value={tracking ? tracking.signedIn.week : users.loggedIn.week}
            sub={tracking ? `${tracking.signedIn.month} in 30 days` : "by last login"}
          />
          <Tile
            icon={Eye}
            label="Visitors, last 7 days"
            value={tracking ? tracking.visitors.week : "-"}
            sub={tracking ? `${tracking.visitors.month} in 30 days` : undefined}
          />
        </div>
      </section>

      {tracking && (
        <section>
          <h2 className="mb-3 text-sm font-semibold tracking-wide text-slate-500 uppercase">Visitors</h2>
          {tracking.since && tracking.since > days[0].day && (
            <p className="mb-3 text-xs text-slate-400">Counting since {shortDate(tracking.since)}; earlier days show 0.</p>
          )}
          <div className="grid gap-3 lg:grid-cols-3">
            <DailyBars title="Visitors per day" note="Each phone or browser once a day, logged in or not" points={tracking.days.map((d) => ({ day: d.day, value: d.visitors }))} />
            <DailyBars title="Active users per day" note="Logged-in accounts that opened the site" points={tracking.days.map((d) => ({ day: d.day, value: d.signedIn }))} />
            <DailyBars title="Page views per day" points={tracking.days.map((d) => ({ day: d.day, value: d.pages }))} />
          </div>
          <div className="mt-3 grid gap-3 lg:grid-cols-3">
            <RankedList title="Most opened pages" rows={tracking.topPages} name={(p) => PAGE_NAMES[p] ?? p} empty="No page views yet" />
            <RankedList title="Where visitors come from" rows={tracking.topReferrers} empty="No outside links yet (direct visits and WhatsApp in-app opens show no source)" />
            <Card className="p-4">
              <h3 className="mb-3 text-sm font-semibold text-slate-800">Phone or computer</h3>
              {deviceTotal === 0 ? (
                <p className="text-xs text-slate-400">No visits yet</p>
              ) : (
                <div className="space-y-3 text-sm">
                  {(
                    [
                      { label: "Phone", value: tracking.device.mobile, icon: Smartphone },
                      { label: "Computer", value: tracking.device.desktop, icon: Monitor },
                    ] as const
                  ).map((d) => (
                    <div key={d.label}>
                      <div className="flex justify-between">
                        <span className="flex items-center gap-1.5 text-slate-700">
                          <d.icon className="size-4 text-slate-400" /> {d.label}
                        </span>
                        <span className="tabular-nums text-slate-900">{Math.round((d.value / deviceTotal) * 100)}%</span>
                      </div>
                      <div className="mt-1 h-1.5 rounded-full bg-slate-100">
                        <div className="h-1.5 rounded-full bg-emerald-600" style={{ width: `${(d.value / deviceTotal) * 100}%` }} />
                      </div>
                    </div>
                  ))}
                  <p className="text-xs text-slate-400">Share of daily visits, 30 days</p>
                </div>
              )}
            </Card>
          </div>
        </section>
      )}

      <section>
        <h2 className="mb-3 text-sm font-semibold tracking-wide text-slate-500 uppercase">Growth and activity</h2>
        <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-3">
          <DailyBars title="New organisers" points={series((d) => d.organiser)} />
          <DailyBars title="New team owner logins" points={series((d) => d.owner)} />
          <DailyBars title="New player logins" points={series((d) => d.player)} />
          <DailyBars title="Tournaments created" points={series((d) => d.tournaments)} />
          <DailyBars title="Players added" note="Registrations, imports and manual adds" points={series((d) => d.players)} />
          <DailyBars title="Bids placed" points={series((d) => d.bids)} />
          <DailyBars title="Scoring actions" note="Balls, wickets, undos sent by scorers" points={series((d) => d.balls)} />
        </div>
      </section>
    </div>
  );
}
