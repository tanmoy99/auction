"use client";

import { useEffect, useRef } from "react";
import { usePathname } from "next/navigation";
import { supabase } from "@/lib/supabase";

const VISITOR_KEY = "cricmitra-visitor";

// "/t/3f2c.../auction" -> "/t/[id]/auction": ids and private tokens in links are never sent
export function pageType(path: string) {
  const parts = path.toLowerCase().split("?")[0].split("/").filter(Boolean);
  const out = parts.slice(0, 4).map((p, i) => {
    if (i > 0 && ["join", "register", "player-login", "bid", "reset-password"].includes(parts[0])) return "[id]";
    if (/^[0-9a-f-]{16,}$/.test(p) || /\d/.test(p) || p.length > 48 || !/^[a-z0-9_.-]+$/.test(p)) return "[id]";
    return p;
  });
  return ("/" + out.join("/")).slice(0, 80);
}

function visitorId() {
  try {
    let id = localStorage.getItem(VISITOR_KEY);
    if (!id || !/^[0-9a-f-]{36}$/.test(id)) {
      id = crypto.randomUUID();
      localStorage.setItem(VISITOR_KEY, id);
    }
    return id;
  } catch {
    return null; // private mode / storage blocked: don't count
  }
}

function shouldTrack(path: string) {
  if (process.env.NODE_ENV !== "production") return false;
  const host = location.hostname;
  if (host === "localhost" || host.startsWith("127.") || host === "0.0.0.0") return false;
  if (navigator.webdriver || /bot|crawl|spider|slurp|lighthouse|headless/i.test(navigator.userAgent)) return false;
  return !/^\/match\/[^/]+\/overlay/.test(path); // stream overlay is a video source, not a person
}

// Counts one visit per browser per day and each page opened, for the admin Tracker tab. Never blocks or errors.
export function SiteTracker() {
  const path = usePathname();
  const last = useRef<string | null>(null);

  useEffect(() => {
    if (!path || last.current === path || !shouldTrack(path)) return;
    const first = last.current === null;
    const visitor = visitorId();
    if (!visitor) return;
    let referrer: string | null = null;
    if (first && document.referrer) {
      try {
        const host = new URL(document.referrer).hostname.replace(/^www\./, "");
        if (host !== location.hostname.replace(/^www\./, "")) referrer = host;
      } catch {}
    }
    const device = window.matchMedia("(pointer: coarse)").matches || window.innerWidth < 768 ? "mobile" : "desktop";
    const timer = setTimeout(() => {
      last.current = path;
      supabase
        .rpc("track_visit", { p_visitor: visitor, p_page: pageType(path), p_device: device, p_referrer: referrer })
        .then(
          () => {},
          () => {},
        );
    }, 1500); // after the page has loaded, so it never competes with real work
    return () => clearTimeout(timer);
  }, [path]);

  return null;
}
