#!/usr/bin/env python3
"""One-time load of the Apple Reminders backup into DanRems' own store.

Reads the JSON that "Back Up All Reminders" wrote (taken before the archive stripped dates and
repeats; the synced CSV can't be used, it drops rotation, outdoor, flex, safety and weekday tags)
and posts it to the DanRems server's /api/push.

  open reminder with a date      -> one item (repeat, tags and kind filled in)
  completed copies of it         -> its completions (matched by list + title), and last_done
  other completed, dated ones    -> one finished item per list + title, with its completions
  undated ones                   -> left out: they are shopping and wish lists

Ids are derived from the Apple ids, so running it again updates the same rows instead of adding
more. A rerun does overwrite whole rows (the server's push is last write wins), so don't rerun
once items have been edited in the app.

    python3 import_backup.py <backup.json>            # dry run: counts, and a kind listing
    python3 import_backup.py <backup.json> --push     # send to the server
"""
import argparse, collections, json, re, sys, urllib.request, uuid

SERVER = "https://home.webuyhairandteeth.com/danrems"
NS = uuid.UUID("6f0d6c0e-3d0b-4d55-9a57-0d2a7e5d0a11")   # fixed, so ids are the same every run
DAYS = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]  # index + 1 = weekday, 1 = Sunday

# First-pass kinds by keyword; the first group that matches wins, so the order matters
# ("Clean and hook up dryer vent" is safety before it is cleaning). Dano corrects the rest in the app.
KINDS = [
    ("safety", r"dryer (water|vent)|generator|go bag|in case of emergency|water pressure|smoke|carbon monoxide"),
    ("money", r"vanguard|investment|retirement|roth|\bira\b|bonds\b|tax|\bdint\b|heloc|\bcash\b|balance|venture card"
              r"|insurance|cell plans|cricket|\bsubs\b|subscribe|prime ending|audible|edassist|close (rj|trg)|finance"
              r"|\bbill\b|family plan|domain registration|keeping house|estimates"),
    ("body", r"haircut|nails\b|beard|ear hair|scrub feet|comb\b|toothbrush head|retainers|deep clean cpap"),
    ("personal", r"workout|blood|lymph|mychart|eye dr|body measurements"
                 r"|calcium|passport|lifegtd|read weekly|vonnegut|awards|marathon|lottery|tickets|zone 2|sunday night"
                 r"|no socks|check mask|hearing aid|holiday dinner|shadow|theater req|decide on"),
    ("maintenance", r"filter|pond|vent\b|\btrap\b|disposal|hot tub|septic|tires|hvac|calibration|\bfix\b|replace"
                    r"|sharpen|\boil\b|season hexclad|defrost|flip|dehumidifier|mosquito|\bmow\b|weed wack|aerate"
                    r"|mulch|deleaf|leaf blow|plumber|roof|afresh|clean cycle|pc fan|spotbot|patio furniture"
                    r"|christmas|bird feeder|plant corn|toothbrush|screen protector|lockbox|\bcharge\b|service"
                    r"|drain|trash day|recycling|move logs|rocks for shed|fireplace|gurgling|\bram\b|solar|govee"
                    r"|airpods|clock|faucet|shed shelves|water heater|under steps"),
    ("cleaning", r"clean|wash|vacuum|\bmop\b|dust|wipe|scrub|\borg\b|reorg|organi[sz]e|drawer|cabinet|closet|room\b"
                 r"|bathroom|garage|\bshed\b|pantry|kitchen|steam|\bpp\b|pomodoro|towel|boxes|good will|iron clothes"
                 r"|landing|counters|island|\btable\b|desk|night stand|linen|shelves|toolbox|bench|fridge|toilet paper"
                 r"|sponge|dish brush|dog beds|bowls|\bbags\b|sock bin|tub edge|laundry|sunscreen|tv stand"),
]

TAGS = re.compile(r"(?i)#(?:sp[\d.]+|fun|wip|outdoor|flex|dated|safety|on(?:sun|mon|tue|wed|thu|fri|sat))\b")
QUESTION = re.compile(r"(?i)#q[ \t]+([^?\n]*\?)")
ROTATION = re.compile(r"(?i)^[ \t]*#rot[ \t]+(.+)$", re.M)


def kind_of(title, notes):
    if re.search(r"(?i)#safety\b", notes):
        return "safety"
    low = title.lower()
    for kind, words in KINDS:
        if re.search(words, low):
            return kind
    return "other"


def uid(*parts):
    return str(uuid.uuid5(NS, "|".join(parts)))


def key(r):
    return (r["list"], r["title"].strip().lower())


def item_from(r):
    """The fields a reminder gives an item, whether it is open or finished."""
    notes = r.get("notes") or ""
    points = re.search(r"(?i)#sp(\d+(?:\.\d+)?)\b", notes)
    on_day = re.search(r"(?i)#on(sun|mon|tue|wed|thu|fri|sat)\b", notes)
    rotation = ROTATION.search(notes)
    body = QUESTION.sub("", TAGS.sub("", ROTATION.sub("", notes)))
    body = "\n".join(line.rstrip() for line in re.sub(r"[ \t]{2,}", " ", body).splitlines() if line.strip())
    due = r.get("due") or ""
    rule = (r.get("recurrence") or [None])[0]
    weekday = on_day and DAYS.index(on_day.group(1).lower()) + 1
    if not weekday and rule and rule.get("daysOfTheWeek"):
        weekday = rule["daysOfTheWeek"][0]["weekday"]
    # Calendar-bound ("date") when it has a clock time, says #dated, or is a weekly or fortnightly
    # weekday habit (Trash Day, Sunday night). A weekday on a long repeat ("every 23 weeks, on
    # Thursday") is only where Apple happened to put it: those count from when last done, and
    # lands_on still pulls them to that weekday.
    calendar = bool(due[11:] or re.search(r"(?i)#dated\b", notes)
                    or (rule and rule.get("daysOfTheWeek") and rule["frequency"] == "week" and rule["interval"] <= 2))
    return {
        "id": uid("item", r["id"]),
        "title": r["title"].strip(),
        "kind": kind_of(r["title"], notes),
        "notes": body or None,
        "points": float(points.group(1)) if points else None,
        "fun": bool(re.search(r"(?i)#fun\b", notes)),
        "wip": bool(re.search(r"(?i)#wip\b", notes)),
        "outdoor": bool(re.search(r"(?i)#outdoor\b", notes)),
        "repeat_every": rule["interval"] if rule else None,
        "repeat_unit": rule["frequency"] if rule else None,
        "repeat_from": "date" if calendar else "done",
        "lands_on": weekday or None,
        "rotation": [t.strip() for t in rotation.group(1).split("|")] if rotation else [],
        "questions": [q.strip() for q in QUESTION.findall(notes)],
        "due": due[:10] or None,
        "due_time": due[11:] or None,
        "apple_id": r["id"],
        "apple_list": r["list"],
    }


def completion(r, item_id):
    return {"id": uid("done", r["id"]), "item_id": item_id, "done_at": r["completionDate"], "apple_id": r["id"]}


def build(reminders):
    items, completions = {}, []
    for r in reminders:
        if not r["completed"] and r.get("due"):
            items[key(r)] = item_from(r)
    open_count = len(items)

    finished = collections.defaultdict(list)
    for r in reminders:
        if not r["completed"]:
            continue
        finished[key(r)].append(r)

    skipped_undated = 0
    for k, copies in finished.items():
        copies.sort(key=lambda r: r["completionDate"])
        if k in items:                               # history of a reminder that is still open
            item = items[k]
            item["last_done"] = copies[-1]["completionDate"]
        else:                                        # finished for good
            dated = [r for r in copies if r.get("due")]
            if not dated:
                skipped_undated += len(copies)
                continue
            copies = dated
            item = item_from(copies[-1])
            # A repeat rule on a finished copy is the series' old rule; the item is over.
            item.update(repeat_every=None, repeat_unit=None, repeat_from="done", lands_on=None,
                        last_done=copies[-1]["completionDate"], done_at=copies[-1]["completionDate"])
            items[k] = item
        completions += [completion(r, item["id"]) for r in copies]
    return list(items.values()), completions, open_count, skipped_undated



def post(path, body):
    req = urllib.request.Request(SERVER + path, json.dumps(body).encode(), {"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as resp:
        return json.load(resp)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("backup")
    ap.add_argument("--push", action="store_true")
    ap.add_argument("--list-kinds", action="store_true", help="print every open item under its kind")
    args = ap.parse_args()

    with open(args.backup, encoding="utf-8") as f:
        reminders = json.load(f)
    items, completions, open_count, skipped = build(reminders)
    live = [i for i in items if not i.get("done_at")]
    print(f"backup: {len(reminders)} reminders")
    print(f"items: {len(items)} ({open_count} open, {len(items) - open_count} finished)")
    print(f"  open: {sum(1 for i in live if i['repeat_every'])} repeating, "
          f"{sum(1 for i in live if i['repeat_from'] == 'date')} calendar-bound, "
          f"{sum(1 for i in live if i['points'] is not None)} with points, "
          f"{sum(1 for i in live if i.get('last_done'))} with history")
    print("  open by kind:", dict(collections.Counter(i["kind"] for i in live).most_common()))
    print(f"completions: {len(completions)}; left out: {skipped} completed with no date (shopping lists)")
    if args.list_kinds:
        for kind in ["safety", "maintenance", "cleaning", "body", "personal", "money", "other"]:
            print(f"\n{kind}: " + "; ".join(sorted(i["title"] for i in live if i["kind"] == kind)))
    if not args.push:
        print("\nDry run. Add --push to send.")
        return

    sent = [0, 0]
    for n in range(0, len(items), 500):
        sent[0] += post("/api/push", {"items": items[n:n + 500]})["items"]
    for n in range(0, len(completions), 1000):
        sent[1] += post("/api/push", {"completions": completions[n:n + 1000]})["completions"]
    print(f"pushed: {sent[0]} items, {sent[1]} completions")


if __name__ == "__main__":
    sys.exit(main())
