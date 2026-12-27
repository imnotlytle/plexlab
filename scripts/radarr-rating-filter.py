#!/usr/bin/env python3
"""Gate Radarr's auto-added new releases on Rotten Tomatoes critics AND audience scores.

Radarr's TMDb import lists can only filter on TMDb's own rating, and Radarr's copy of RT data
is too sparse to use (critics score for 3 of 36 auto-added movies, audience score never). So
the lists add candidates UNMONITORED (nothing downloads), and this script reads both scores
straight from rottentomatoes.com and decides:

  pass     -> monitor it and trigger a search (it downloads)
  fail     -> delete it and add an import exclusion so no list re-adds it
  pending  -> leave it unmonitored until RT has enough data

Rules (Pat, 2026-11-13 — replaces the IMDb > 5.0 / RT >= 50 bar from 2026-10-25):
  - Download only when Tomatometer >= 80 AND Popcornmeter (audience) >= 80.
  - Scores with fewer than MIN_REVIEWS critic reviews are too noisy to act on: such a movie
    stays pending (never passes, never gets permanently excluded on an early score).
  - Only movies carrying the `auto-trending` tag and added on/after the lists' creation date
    are ever touched, so nothing Pat owned before the lists existed can match.
  - A movie someone explicitly requested through Seerr is never deleted, whatever its score.
  - Already-downloaded movies that fail are KEPT unless --purge-downloaded is passed: the new
    bar decides what downloads from now on, not what stays on disk.
  - If Rotten Tomatoes can't be reached or its page format changes, nothing is deleted.

Usage: radarr-rating-filter.py [--apply] [--purge-downloaded]     (default is a dry run)
"""
import json
import os
import re
import sys
import time
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from datetime import datetime

RADARR = "http://127.0.0.1:7878/api/v3"
SEERR = "http://127.0.0.1:5055/api/v1"
RADARR_CFG = "/config/radarr.xml"
SEERR_CFG = "/config/seerr-settings.json"
CACHE = "/cache/rt.json"
TAG_LABEL = "auto-trending"
LISTS_CREATED = "2026-10-18"
CRITICS_MIN = 80        # greater than or equal
AUDIENCE_MIN = 80       # greater than or equal
MIN_REVIEWS = 20        # critic reviews before a score is trusted either way
CACHE_HOURS = 24
UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/130 Safari/537.36"

APPLY = "--apply" in sys.argv
PURGE = "--purge-downloaded" in sys.argv
RK = ET.parse(RADARR_CFG).getroot().find("ApiKey").text


def radarr(method, path, body=None):
    req = urllib.request.Request(RADARR + path, method=method,
                                 data=json.dumps(body).encode() if body is not None else None,
                                 headers={"X-Api-Key": RK, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=120) as r:
        raw = r.read()
    return json.loads(raw) if raw else None


def seerr_requested_tmdb_ids():
    """tmdbIds anyone has explicitly requested — those are protected from deletion."""
    try:
        key = json.load(open(SEERR_CFG))["main"]["apiKey"]
    except Exception:
        return None                       # unknown -> caller refuses to delete anything
    ids, skip = set(), 0
    while True:
        req = urllib.request.Request(f"{SEERR}/request?take=100&skip={skip}&filter=all",
                                     headers={"X-Api-Key": key})
        d = json.loads(urllib.request.urlopen(req, timeout=60).read())
        for r in d.get("results", []):
            if r.get("type") == "movie":
                ids.add((r.get("media") or {}).get("tmdbId"))
        skip += 100
        if skip >= d.get("pageInfo", {}).get("results", 0):
            return ids


# --- Rotten Tomatoes ------------------------------------------------------------------------

def rt_get(url):
    time.sleep(1)                         # be polite; this runs unattended every hour
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=30) as r:
        return r.read().decode("utf-8", "replace")


def rt_parse(page):
    """(year, critics %, audience %, critic review count) from a movie page."""
    def block(name):
        m = re.search(r'"%s":\{([^}]*)\}' % name, page)
        return m.group(1) if m else ""
    def pct(b):
        m = re.search(r'"scorePercent":"(\d+)%"', b)
        return int(m.group(1)) if m else None
    crit, aud = block("criticsScore"), block("audienceScore")
    if not crit:
        raise ValueError("no criticsScore block — RT page format changed?")
    year = re.search(r'"releaseYear":"(\d{4})', page)
    reviews = re.search(r'"reviewCount":(\d+)', crit)
    return (int(year.group(1)) if year else None, pct(crit), pct(aud),
            int(reviews.group(1)) if reviews else 0)


def rt_find_slug(title, year):
    """Search RT by title; take the first result whose release year is within a year of Radarr's."""
    html = rt_get("https://www.rottentomatoes.com/search?search=" + urllib.parse.quote(title))
    slugs = list(dict.fromkeys(re.findall(r'href="https://www\.rottentomatoes\.com/m/([a-z0-9_]+)"', html)))
    for slug in slugs[:5]:
        try:
            y = rt_parse(rt_get(f"https://www.rottentomatoes.com/m/{slug}"))[0]
        except Exception:
            continue
        if y and year and abs(y - year) <= 1:
            return slug
    return None


def rt_scores(m, cache):
    """Cached per tmdbId; the slug is kept for good, the scores refresh every CACHE_HOURS."""
    key = str(m["tmdbId"])
    c = cache.get(key, {})
    if c.get("fetched", 0) > time.time() - CACHE_HOURS * 3600:
        return c
    slug = c.get("slug") or rt_find_slug(m["title"], m.get("year"))
    c = {"slug": slug, "fetched": time.time()}
    if slug:
        _, c["critics"], c["audience"], c["reviews"] = rt_parse(
            rt_get(f"https://www.rottentomatoes.com/m/{slug}"))
    cache[key] = c
    return c


def verdict(s):
    crit, aud, n = s.get("critics"), s.get("audience"), s.get("reviews") or 0
    if n < MIN_REVIEWS:
        return "pending"
    if (crit is not None and crit < CRITICS_MIN) or (aud is not None and aud < AUDIENCE_MIN):
        return "fail"
    if crit is None or aud is None:
        return "pending"
    return "pass"


# --- main -----------------------------------------------------------------------------------

tags = {t["label"]: t["id"] for t in radarr("GET", "/tag")}
tag = tags.get(TAG_LABEL)
if tag is None:
    sys.exit(f"no '{TAG_LABEL}' tag in Radarr — nothing to do")

try:
    cache = json.load(open(CACHE))
except Exception:
    cache = {}

requested = seerr_requested_tmdb_ids()
queue = radarr("GET", "/queue?pageSize=500").get("records", [])
movies = [m for m in radarr("GET", "/movie")
          if tag in (m.get("tags") or []) and (m.get("added") or "")[:10] >= LISTS_CREATED]

rt_ok = True
print(f"{datetime.now():%Y-%m-%d %H:%M} | {'APPLY' if APPLY else 'DRY RUN'} | "
      f"{len(movies)} auto-trending movies | seerr protection: "
      f"{'on' if requested is not None else 'UNAVAILABLE - deletes disabled'}")

to_search = []
counts = {"pass": 0, "fail": 0, "pending": 0, "kept": 0}
for m in sorted(movies, key=lambda x: x["title"]):
    try:
        s = rt_scores(m, cache)
    except Exception as e:
        rt_ok = False
        s = {}
        print(f"  RT lookup failed for {m['title']}: {e}")
    v = verdict(s)
    label = (f"{m['title'][:38]:<38} critics={s.get('critics')!s:<4} "
             f"audience={s.get('audience')!s:<4} reviews={s.get('reviews')!s:<4}")

    if v == "fail":
        why = None
        if requested is None or m.get("tmdbId") in requested:
            why = "requested in Seerr" if requested else "Seerr unreachable"
        elif not rt_ok:
            why = "RT unreachable this run"
        elif m["hasFile"] and not PURGE:
            why = "already downloaded"
        if why:
            counts["kept"] += 1
            print(f"  KEEP    {label} fails, but {why}")
            continue
        counts["fail"] += 1
        print(f"  DELETE  {label} {'(has file)' if m['hasFile'] else ''}")
        if APPLY:
            for q in queue:
                if q.get("movieId") == m["id"]:
                    radarr("DELETE", f"/queue/{q['id']}?removeFromClient=true&blocklist=false")
            radarr("DELETE", f"/movie/{m['id']}?deleteFiles=true&addImportExclusion=true")

    elif v == "pass":
        counts["pass"] += 1
        if not m["monitored"]:
            print(f"  MONITOR {label}")
            if APPLY:
                m["monitored"] = True
                radarr("PUT", f"/movie/{m['id']}", m)
                if not m["hasFile"]:
                    to_search.append(m["id"])

    else:
        counts["pending"] += 1
        if m["monitored"] and not m["hasFile"]:
            print(f"  HOLD    {label} not enough RT data yet - unmonitoring until rated")
            if APPLY:
                m["monitored"] = False
                radarr("PUT", f"/movie/{m['id']}", m)

if APPLY and to_search:
    radarr("POST", "/command", {"name": "MoviesSearch", "movieIds": to_search})

try:
    os.makedirs(os.path.dirname(CACHE), exist_ok=True)
    json.dump(cache, open(CACHE, "w"))
except Exception as e:
    print(f"  (could not save RT cache: {e})")

print(f"  -> pass {counts['pass']} | delete {counts['fail']} | pending {counts['pending']} | "
      f"kept {counts['kept']}" + ("" if APPLY else "  (dry run, nothing changed)"))
