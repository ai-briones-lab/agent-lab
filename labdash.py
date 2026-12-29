#!/usr/bin/env python3
"""labdash: the web dashboard for Agent Lab, started by "./lab dashboard".

Standard library only. The pages are plain server-rendered HTML that work without
JavaScript (they reload themselves). With JavaScript, /app.js swaps in fresh content
every few seconds and adds tooltips. Nothing here changes a project; the one page that acts
is /login (signing in to Claude again, lablogin.py). It and the pages that show what was said
in a chat (/chats, /chat; labchat.py) are guarded in "closed".
Every string that comes from an agent (commits, tasks, notes, logs, state) is escaped.

The look is a terminal's: one monospace font, hairlines, no decoration. It comes in a few
themes (THEMES); the viewer picks one with the links at the foot of a page, and the choice
is kept in a cookie of their browser.
"""
import gzip
import hashlib
import hmac
import html
import ipaddress
import json
import os
import re
import secrets as rnd
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, urlparse

import labchat
import lablogin
import labstat
from labstat import BIG_CONTEXT, ago, code_repo, plural, progress_text, repo_text, session_text, short, tokens

DAY = 86400
STALL_SECONDS = 3 * 3600   # agents running, but no commit for this long

# state -> (colour class, glyph). The glyph and the word carry the meaning; colour only helps.
STATES = {
    "running": ("live", "●"), "chat": ("live", "●"), "done": ("done", "✓"),
    "backoff": ("warn", "▲"), "stuck": ("warn", "▲"), "needs-login": ("warn", "▲"),
    "error": ("bad", "✕"), "missing": ("bad", "✕"),
    "turn": ("turn", "◆"), "quiet": ("idle", "◌"), "finished": ("idle", "✓"),
    "waiting": ("idle", "◌"), "starting": ("idle", "◌"), "stopping": ("idle", "◌"),
    "paused": ("idle", "❙❙"), "stopped": ("idle", "■"),
}

CSS = """
*{box-sizing:border-box}html{-webkit-text-size-adjust:100%}
body{margin:0;background:var(--bg);color:var(--ink);font:15px/1.45 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif}
a{color:inherit;text-decoration:none}a:hover{text-decoration:underline}
.wrap{max-width:1180px;margin:0 auto;padding:0 16px}
.top{position:sticky;top:0;z-index:5;background:color-mix(in srgb,var(--bg) 86%,transparent);
backdrop-filter:blur(10px);-webkit-backdrop-filter:blur(10px);border-bottom:1px solid var(--line)}
.top .wrap{display:flex;justify-content:space-between;align-items:center;gap:10px;height:48px}
.crumbs{font-weight:650;font-size:16px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.crumbs a{color:var(--mute);font-weight:500}.crumbs .sep{color:var(--axis);margin:0 6px;font-weight:400}
.logo{display:inline-block;width:10px;height:10px;border-radius:3px;background:var(--series);margin-right:8px}
#live{font-size:12px;color:var(--mute);white-space:nowrap;font-variant-numeric:tabular-nums}
#live.on:before,#live.off:before{content:"";display:inline-block;width:7px;height:7px;border-radius:50%;
background:var(--good);margin-right:6px;animation:pulse 2s infinite}
#live.off:before{background:var(--bad);animation:none}
main{padding:16px 0 40px}
h2{font-size:17px;margin:0;font-weight:650}
h3{font-size:12px;margin:0 0 10px;font-weight:650;color:var(--mute);text-transform:uppercase;letter-spacing:.05em}
.mute{color:var(--mute)}.small{font-size:13px}.num{font-variant-numeric:tabular-nums}
code,.mono{font:12px/1.5 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace}
.card{background:var(--card);border:1px solid var(--line);border-radius:14px;padding:16px;box-shadow:var(--shadow);min-width:0}
.grid{display:grid;gap:14px}.stack{display:grid;gap:14px;align-content:start;min-width:0}
.tiles{grid-template-columns:repeat(3,1fr);margin-bottom:14px}
.projects{grid-template-columns:repeat(auto-fill,minmax(min(100%,440px),1fr))}
@media (min-width:980px){.cols{grid-template-columns:minmax(0,3fr) minmax(0,2fr)}}
.tile{padding:12px 14px}.tile .k{font-size:12px;color:var(--mute)}
.tile .v{font-size:26px;font-weight:650;line-height:1.2;letter-spacing:-.01em}
.tile .v small{font-size:14px;font-weight:500;color:var(--mute);letter-spacing:0}
.tile .s{font-size:12px;color:var(--mute);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.row{display:flex;justify-content:space-between;align-items:center;gap:10px}
.pill{display:inline-flex;align-items:center;gap:6px;padding:2px 10px 2px 8px;border-radius:99px;font-size:12px;
font-weight:600;white-space:nowrap;--c:var(--idle);--ci:var(--mute);background:color-mix(in srgb,var(--c) 16%,transparent)}
.pill i{font-style:normal;font-size:9px;color:var(--ci)}
.p-live{--c:var(--good);--ci:var(--good-ink)}.p-live i{animation:pulse 2s infinite}
.p-done{--c:var(--series);--ci:var(--series)}.p-warn{--c:var(--warn);--ci:var(--warn-ink)}
.p-turn{--c:var(--series);--ci:var(--ink)}.p-bad{--c:var(--bad);--ci:var(--bad-ink)}
@keyframes pulse{50%{opacity:.35}}
@media (prefers-reduced-motion:reduce){*{animation:none!important}}
.bar{display:flex;gap:2px;height:8px;margin:12px 0 8px}.bar span{border-radius:4px;min-width:3px}
.b-done{background:var(--series)}.b-doing{background:color-mix(in srgb,var(--series) 45%,var(--card))}
.b-todo{background:var(--line)}
.headline{display:flex;align-items:flex-end;justify-content:space-between;gap:12px;margin-top:10px}
.pct{font-size:30px;font-weight:650;line-height:1;letter-spacing:-.02em}.pct small{display:block;font-size:14px;font-weight:500;color:var(--mute);margin-top:6px;letter-spacing:0;line-height:1.3}
.spark{width:120px;height:34px;flex:none;overflow:visible}
.spark path,.plot path{vector-effect:non-scaling-stroke;fill:none;stroke-width:2;stroke:var(--series);stroke-linejoin:round}
.spark .area,.plot .area{stroke:none;fill:var(--series);opacity:.12}
.agents{margin-top:10px;border-top:1px solid var(--line)}
.agent{display:grid;grid-template-columns:auto minmax(0,1fr) auto;gap:0 10px;align-items:center;padding:7px 0;
border-bottom:1px solid var(--line);font-size:13px}
.agent .who{font-weight:650;white-space:nowrap}.agent .who span{font-weight:400;color:var(--mute)}
.agent .now{color:var(--mute);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.foot{margin-top:10px;font-size:12px;color:var(--mute);display:flex;flex-wrap:wrap;gap:2px 14px}
.alerts{margin-bottom:14px;padding:6px 16px}
.alert{display:grid;grid-template-columns:18px minmax(0,1fr);gap:8px;padding:8px 0;font-size:14px;border-bottom:1px solid var(--line)}
.alert:last-child{border:0}.alert i{font-style:normal;font-size:11px;line-height:21px;text-align:center}
.a-bad i{color:var(--bad-ink)}.a-warn i{color:var(--warn-ink)}.alert b{font-weight:650}
.ok{color:var(--good-ink)}
.hero{display:grid;grid-template-columns:auto minmax(0,1fr);gap:18px;align-items:center}
.ring{position:relative;width:96px;height:96px}.ring svg{width:96px;height:96px;transform:rotate(-90deg)}
.ring circle{fill:none;stroke-width:9;stroke:var(--line)}.ring .fg{stroke:var(--series);stroke-linecap:round}
.ring div{position:absolute;inset:0;display:grid;place-content:center;text-align:center;font-size:22px;font-weight:650;line-height:1.1}
.ring div small{display:block;font-size:11px;font-weight:500;color:var(--mute)}
.facts{display:grid;grid-template-columns:repeat(auto-fill,minmax(104px,1fr));gap:10px 14px}
.facts div{min-width:0}.facts .k{font-size:12px;color:var(--mute)}.facts .v{font-weight:650;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.legend{display:flex;flex-wrap:wrap;gap:4px 14px;font-size:12px;color:var(--mute);margin-bottom:10px}
.legend i{display:inline-block;width:10px;height:10px;border-radius:3px;margin-right:5px;vertical-align:-1px;background:var(--c)}
.legend .lg-seg{--c:var(--series)}.legend .lg-line{height:2px;vertical-align:3px;border-radius:0}.legend .tick{width:2px;border-radius:0;margin-left:4px}
.chart{position:relative;height:170px;margin:6px 34px 0 30px}
.plot{position:absolute;inset:0;width:100%;height:100%;overflow:visible}
.plot .total{stroke:var(--axis);stroke-width:1.5}
.gl{position:absolute;left:0;right:0;border-top:1px solid var(--line)}.gl.base{border-color:var(--axis)}
.gl span,.endl{position:absolute;font-size:11px;color:var(--mute);font-variant-numeric:tabular-nums}
.gl span{right:100%;margin-right:6px;transform:translateY(-50%);top:0}
.endl{left:100%;margin-left:6px;transform:translateY(50%);font-weight:650;color:var(--ink)}
.hit{position:absolute;top:0;bottom:0}.hit:hover{border-left:1px solid var(--axis)}
.hit b{position:absolute;left:-5px;width:9px;height:9px;margin-bottom:-4.5px;border-radius:50%;background:var(--series);
box-shadow:0 0 0 2px var(--card);opacity:0}.hit:hover b{opacity:1}
.xax{display:flex;justify-content:space-between;font-size:11px;color:var(--mute);margin:6px 34px 0 30px;font-variant-numeric:tabular-nums}
.lane{display:grid;grid-template-columns:86px minmax(0,1fr);align-items:center;gap:8px;font-size:12px;margin-bottom:6px}
.lane .who{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.lane .who b{font-weight:650}
.track{position:relative;height:22px;background:linear-gradient(var(--line),var(--line)) 0 7px/100% 1px no-repeat}
.seg{position:absolute;top:1px;height:13px;min-width:3px;border-radius:4px;background:var(--series);box-shadow:0 0 0 1px var(--card)}
.seg.fail{background:var(--bad)}.seg.live{background:var(--good);animation:pulse 2s infinite}
.cm{position:absolute;top:16px;width:2px;height:6px;margin-left:-1px;background:var(--ink);opacity:.75}
.tl-ax{margin:2px 0 0 94px}
.sec{margin-top:16px}.sec:first-child{margin-top:0}
.task{display:grid;grid-template-columns:16px minmax(0,1fr) auto;gap:2px 8px;padding:7px 0;border-bottom:1px solid var(--line);font-size:14px}
.task:last-child{border:0}.task .g{font-size:10px;line-height:20px;text-align:center;color:var(--mute)}
.t-done .g{color:var(--series)}.t-doing .g{color:var(--good-ink);animation:pulse 2s infinite}
.t-done .tt{color:var(--mute)}.task .meta{grid-column:2/4;font-size:12px;color:var(--mute);overflow-wrap:anywhere}
.chip{font-size:11px;font-weight:600;padding:1px 7px;border-radius:99px;background:var(--line);color:var(--mute);white-space:nowrap;align-self:start;margin-top:1px}
details>summary{cursor:pointer;font-size:13px;color:var(--mute);padding:8px 0;list-style:none;user-select:none}
details>summary::-webkit-details-marker{display:none}details>summary:before{content:"▸ "}details[open]>summary:before{content:"▾ "}
.acard{padding:10px 0;border-bottom:1px solid var(--line)}.acard:last-child{border:0;padding-bottom:0}.acard:first-of-type{padding-top:0}
.acts{margin-top:6px;color:var(--mute);overflow-wrap:anywhere}.acts div{padding-left:14px;text-indent:-14px}
.k-tool:before{content:"› ";color:var(--series)}.k-say:before{content:"“ ";color:var(--axis)}
.k-error:before,.k-retry:before{content:"✕ ";color:var(--bad-ink)}.k-end:before{content:"✓ ";color:var(--good-ink)}
.k-error,.k-retry{color:var(--bad-ink)}
.commit{display:grid;grid-template-columns:auto minmax(0,1fr);gap:0 10px;padding:6px 0;border-bottom:1px solid var(--line);font-size:14px}
.commit:last-child{border:0}.commit code{color:var(--mute);line-height:21px}.commit .meta{grid-column:2;font-size:12px;color:var(--mute)}
.msg{padding:8px 0;border-bottom:1px solid var(--line);font-size:14px;overflow-wrap:anywhere}.msg:last-child{border:0}
pre{white-space:pre-wrap;overflow-wrap:anywhere;margin:0;font:12px/1.5 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;color:var(--mute)}
.filters{display:none;gap:6px;margin-bottom:12px;flex-wrap:wrap}.js .filters{display:flex}
.filters button{font:inherit;font-size:13px;font-weight:600;padding:4px 12px;border-radius:99px;border:1px solid var(--line);
background:var(--card);color:var(--mute);cursor:pointer}
body:not([data-f]) .filters [data-f=all],body[data-f=all] .filters [data-f=all],body[data-f=say] .filters [data-f=say],
body[data-f=tool] .filters [data-f=tool],body[data-f=error] .filters [data-f=error]{background:var(--ink);color:var(--bg);border-color:var(--ink)}
.sess{font-size:12px;font-weight:650;color:var(--mute);text-transform:uppercase;letter-spacing:.05em;padding:14px 0 6px;border-bottom:1px solid var(--line)}
.sess:first-child{padding-top:0}
.ln{padding:5px 0 5px 16px;text-indent:-16px;border-bottom:1px solid var(--line);overflow-wrap:anywhere;font-size:14px}
.ln.k-tool,.ln.k-error,.ln.k-retry{font:12px/1.6 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace}
.ln.k-tool{color:var(--mute)}.ln.k-tool b{color:var(--ink);font-weight:600}
body[data-f=say] .ln:not(.k-say),body[data-f=tool] .ln:not(.k-tool),
body[data-f=error] .ln:not(.k-error):not(.k-retry){display:none}
#tip{position:fixed;z-index:9;pointer-events:none;max-width:260px;padding:6px 9px;border-radius:8px;font-size:12px;line-height:1.4;
background:var(--ink);color:var(--bg);white-space:pre-line;box-shadow:0 4px 14px rgba(0,0,0,.25);display:none}
[data-tip]{cursor:default}
body,code,.mono,pre,.ln,.filters button{font-family:var(--mono)}
body{font-size:13px;line-height:1.55}code,.mono,pre{font-size:12px}
.card{border-radius:0;box-shadow:none}
.crumbs{font-size:14px}.logo{width:auto;height:auto;background:none;border-radius:0;color:var(--series)}
.logo:before{content:">_"}
h2{font-size:15px}h3{font-size:12px;letter-spacing:.08em}
.tile .v{font-size:24px}.pct{font-size:28px}
.pill{border-radius:0;background:none;padding:0;gap:0;color:var(--ci);font-weight:500}
.pill i{margin-right:6px;font-size:10px}
.bar{height:10px;gap:0}.bar span{border-radius:0}
.chip{border-radius:0;background:none;border:1px solid var(--line);font-weight:500}
.seg{border-radius:0;box-shadow:none;height:12px}.legend i{border-radius:0}
.ring .fg{stroke-linecap:butt}.ring circle{stroke-width:7}
.agent,.task,.commit,.msg,.alert,.ln{font-size:13px}
.filters button{border-radius:0}#tip{border-radius:0}
.spark path,.plot path{stroke-width:1.5}
.said{margin:8px 0 0;overflow-wrap:anywhere}
.sect{display:flex;justify-content:space-between;align-items:baseline;gap:12px;margin:26px 0 10px}.sect:first-child{margin-top:0}
html .sect h2:before,html h2.plain:before{content:none}.sect span{font-size:12px;color:var(--mute)}
.chats{margin-top:12px;border-top:1px solid var(--line)}
.chat{padding:4px 0 10px;border-bottom:1px solid var(--line)}
.chead{display:block;padding:8px 0 4px;min-height:44px}a.chead:hover{text-decoration:none}a.chead:hover b{text-decoration:underline}
.chead .row{align-items:flex-start}.chead b{font-weight:650;overflow-wrap:anywhere}.chead .pill{line-height:1.55}
.when{font-size:12px;color:var(--mute)}
.sub{display:grid;grid-template-columns:14px minmax(0,1fr);gap:0 8px;padding:5px 0 5px 10px;margin-left:3px;border-left:1px solid var(--axis)}
.sub i{font-style:normal;font-size:9px;line-height:20px;text-align:center;color:var(--mute)}.sub.live i{color:var(--good-ink);animation:pulse 2s infinite}
.sub span{overflow-wrap:anywhere}.sub.end span{color:var(--mute)}
.chat details{margin-left:3px}.chat summary,.alerts summary,.fold>summary{min-height:44px;padding:12px 0}
.quiet{display:grid;grid-template-columns:minmax(0,1fr) auto;gap:0 12px;padding:10px 0;min-height:44px;border-bottom:1px solid var(--line)}
.quiet .when:last-child{grid-column:1/3;overflow-wrap:anywhere}
.fold>summary{font-size:15px;color:var(--ink)}
.logins{display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:2px 14px;min-height:44px;padding:10px 0;
border-top:1px solid var(--line);font-size:13px}.logins .mute{font-size:12px}
.acts2{display:flex;flex-wrap:wrap;gap:0 18px;font-size:12px}.acts2 a{color:var(--mute);min-height:44px;display:inline-flex;align-items:center}
.acts2 a:first-child{color:var(--ink)}
.read{max-width:920px;margin:0 auto}.read .card{margin-bottom:14px}
.ev{margin:0 0 4px;min-width:0;overflow-wrap:anywhere}.ev-say{margin:18px 0}
.who{font-size:12px;color:var(--mute);margin-bottom:4px}.at{float:right;margin-left:10px;font-size:11px;color:var(--mute);font-weight:400;font-variant-numeric:tabular-nums}
.prose{white-space:pre-wrap;font-size:14px;line-height:1.6}.prose+.prose,.prose+pre,pre+.prose{margin-top:8px}.lk{text-decoration:underline;text-underline-offset:2px}
.prose code{background:var(--line);padding:0 4px}
.ev-you{border-left:3px solid var(--good);padding:2px 0 2px 12px}
.read pre{padding:8px 10px;border-left:1px solid var(--axis);margin:0 0 6px;color:var(--ink)}.read pre.out{color:var(--mute)}.read pre.code{border:1px solid var(--line);margin-top:8px}
.read pre.in{max-height:none}.gap,.hk{display:block;color:var(--mute);font-size:11px;padding:4px 0}
.read summary{padding:7px 0;min-height:34px;overflow-wrap:anywhere}.tool>summary b{color:var(--ink);font-weight:600}.td{color:var(--mute)}
.ev-note{color:var(--mute)}.ev-note>summary{font-size:12px}.mid{text-align:center;font-size:12px;border-top:1px dashed var(--axis);padding-top:6px}
.bad,.read pre.bad{color:var(--bad-ink)}.now{color:var(--good-ink);margin-left:8px}.tool .bad,.tool .mute{margin-left:8px}
.day{text-align:center;font-size:12px;color:var(--mute);margin:20px 0 10px}
.read{--add:#2ea043;--del:#e5484d}.plus{color:var(--add);font-weight:600}.minus{color:var(--del);font-weight:600}.pm{margin-left:10px;white-space:nowrap}
.chg>summary,.flatrow{color:var(--ink)}.flatrow{padding:7px 0;font-size:13px}.path{font-weight:600}
.diff{border:1px solid var(--line);font:12px/1.55 var(--mono);margin-bottom:6px;white-space:pre-wrap;overflow-wrap:anywhere;tab-size:4}
.diff span{display:block;padding:0 8px;border-left:3px solid transparent}.diff .hk{background:var(--line);padding:2px 8px}
.diff .add{background:color-mix(in srgb,var(--add) 17%,transparent);border-left-color:var(--add)}
.diff .del{background:color-mix(in srgb,var(--del) 17%,transparent);border-left-color:var(--del)}
.go{display:flex;align-items:center;gap:8px;min-height:44px;flex-wrap:wrap}.go:hover{text-decoration:underline}
.pick{display:block;padding:10px 0;min-height:44px;border-bottom:1px solid var(--line)}.pick b{font-weight:650;overflow-wrap:anywhere}
.older{display:block;text-align:center;padding:14px;border:1px solid var(--line);color:var(--mute);margin-bottom:14px}
body[data-f=edit] .filters [data-f=edit]{background:var(--ink);color:var(--bg);border-color:var(--ink)}
body[data-f=say] .ev:not(.ev-say),body[data-f=tool] .ev:not(.ev-tool),body[data-f=edit] .ev:not(.ev-edit),body[data-f=error] .ev:not(.ev-err){display:none}
.read .filters button{min-height:36px}
@media (max-width:600px){.read .filters button{padding:4px 8px;font-size:12px}.agent{grid-template-columns:minmax(0,1fr) auto}.agent .pill{grid-area:1/2}
.agent .now{grid-area:2/1/3/3;white-space:normal;display:-webkit-box;-webkit-box-orient:vertical;-webkit-line-clamp:2}
.themes a{padding:12px 1px}.themes{align-items:center}}
.themes{padding:0 0 28px;font-size:12px;color:var(--mute);display:flex;flex-wrap:wrap;gap:2px 12px}
.themes a.on{color:var(--ink)}.themes a.on:before{content:"["}.themes a.on:after{content:"]"}
"""

# The looks. A theme is a palette and a family of rules; "mono" follows the system's light or dark
# setting, the others are fixed. The choice is a cookie, set by the links at the foot of each page.
THEMES = {"mono": "mono", "paper": "mono", "tokyo": "tokyo", "ember": "ember", "sand": "ember", "phosphor": "phosphor"}
DEFAULT_THEME = "mono"
PALETTES = {
    "mono": "color-scheme:dark;--bg:#0a0a0a;--card:#0a0a0a;--ink:#ededed;--mute:#8a8a8a;--line:#242424;--axis:#3d3d3d;"
            "--series:#ededed;--good:#ff6a1a;--warn:#f5c518;--bad:#ff4d4d;--idle:#666;"
            "--good-ink:#ff7a33;--warn-ink:#f5c518;--bad-ink:#ff6b6b",
    "paper": "color-scheme:light;--bg:#fafaf7;--card:#fafaf7;--ink:#141414;--mute:#6a6a66;--line:#e3e3de;--axis:#bdbdb7;"
             "--series:#141414;--good:#e8590c;--warn:#d99a00;--bad:#d32f2f;--idle:#8a8a84;"
             "--good-ink:#c2410c;--warn-ink:#8f5f00;--bad-ink:#b3262a",
    "tokyo": "color-scheme:dark;--bg:#16161e;--card:#1a1b26;--ink:#c0caf5;--mute:#7f88b3;--line:#292e42;--axis:#414868;"
             "--series:#7aa2f7;--good:#9ece6a;--warn:#e0af68;--bad:#f7768e;--idle:#565f89;"
             "--good-ink:#9ece6a;--warn-ink:#e0af68;--bad-ink:#f7768e;--accent:#bb9af7;--strip:#1f2335",
    "ember": "color-scheme:dark;--bg:#1d2021;--card:#282828;--ink:#ebdbb2;--mute:#a89984;--line:#3c3836;--axis:#665c54;"
             "--series:#fabd2f;--good:#b8bb26;--warn:#fe8019;--bad:#fb4934;--idle:#928374;"
             "--good-ink:#b8bb26;--warn-ink:#fe8019;--bad-ink:#fb4934;--aqua:#8ec07c",
    "sand": "color-scheme:light;--bg:#fbf1c7;--card:#f6e9b9;--ink:#3c3836;--mute:#7c6f64;--line:#dfcfa4;--axis:#bdae93;"
            "--series:#b57614;--good:#79740e;--warn:#af3a03;--bad:#cc241d;--idle:#928374;"
            "--good-ink:#79740e;--warn-ink:#af3a03;--bad-ink:#9d0006;--aqua:#427b58",
    "phosphor": "color-scheme:dark;--bg:#030603;--card:#060b06;--ink:#b9f6c1;--mute:#5f9368;--line:#17361c;--axis:#2a5c33;"
                "--series:#3dff7f;--good:#3dff7f;--warn:#ffc53d;--bad:#ff5f56;--idle:#4f7a56;"
                "--good-ink:#3dff7f;--warn-ink:#ffc53d;--bad-ink:#ff6e66",
}
FAMILIES = {
    "mono": """
.card{border:0;border-top:1px solid var(--axis);padding:14px 0 6px;background:none}
.grid,.stack{gap:26px}.projects{gap:30px 40px}.cols{gap:26px 48px}
.tiles{gap:0;border-bottom:1px solid var(--line);margin-bottom:26px}.tile{border:0;padding:4px 14px 14px 0}
.tile .v,.pct{font-weight:300;font-size:34px;letter-spacing:-.03em}
h3{text-transform:lowercase;letter-spacing:0;font-size:13px;font-weight:500;color:var(--ink)}
h3:before{content:"$ ";color:var(--good)}
h2:before{content:"~/";color:var(--mute);font-weight:400}
.logo{color:var(--good)}
.top{background:var(--bg);backdrop-filter:none;-webkit-backdrop-filter:none}
.pill{font-weight:400}
.p-done{--c:var(--ink);--ci:var(--ink)}
.bar{height:3px}.b-doing{background:var(--good)}
.seg{background:color-mix(in srgb,var(--ink) 72%,var(--bg));height:8px;top:3px}.seg.live{background:var(--good)}
.legend i.lg-seg{--c:color-mix(in srgb,var(--ink) 72%,var(--bg))}
.ring circle{stroke-width:3}
.t-doing .g,.k-tool:before{color:var(--good)}.t-done .g{color:var(--mute)}
.alerts{border-top-color:var(--warn);padding:6px 0;margin-bottom:26px}
.spark .area,.plot .area{opacity:.07}
.chip{border:0;color:var(--mute);padding:0}
.themes{border-top:1px solid var(--line);padding-top:12px}
""",
    "tokyo": """
.card{border-radius:8px;border:1px solid var(--line);overflow:hidden}
.card>h3:first-child{margin:-16px -16px 14px;padding:7px 16px;background:var(--strip);border-bottom:1px solid var(--line);color:var(--accent)}
.card>h3:first-child:before{content:"● ● ●  ";letter-spacing:0;color:var(--axis)}
.sec>h3{color:var(--accent)}
.top{background:var(--strip);border-bottom:0;backdrop-filter:none;-webkit-backdrop-filter:none}
.top .wrap{height:34px;max-width:none;padding:0}
.crumbs{background:var(--series);color:var(--bg);height:34px;line-height:34px;padding:0 14px;font-weight:700}
.crumbs a{color:var(--bg);opacity:.75}.crumbs .sep{color:var(--bg);opacity:.5}.logo{color:var(--bg)}
#live{background:var(--line);height:34px;line-height:34px;padding:0 14px;color:var(--ink)}
.pill{background:color-mix(in srgb,var(--c) 14%,transparent);padding:1px 8px;border-radius:4px}
.p-done{--c:var(--accent);--ci:var(--accent)}
.bar{height:6px;gap:2px}.bar span{border-radius:3px}
.chip{border-radius:4px;border:0;background:var(--line)}
.seg{border-radius:3px}
.tile .k,h2 a{color:var(--series)}
.commit code{color:var(--warn)}.task code{color:var(--idle)}
.k-tool:before{color:var(--accent)}
""",
    "ember": """
.card{border:1px solid var(--line);border-left:3px solid var(--axis)}
h3{display:inline-block;background:var(--series);color:var(--bg);padding:1px 8px;letter-spacing:.06em}
.sec>h3{background:var(--aqua)}
.top{background:var(--card);border-bottom:2px solid var(--series);backdrop-filter:none;-webkit-backdrop-filter:none}
.tile{border-left-color:var(--series)}.tile .k{text-transform:uppercase;letter-spacing:.06em;font-size:11px}
.pill{background:var(--c);color:var(--bg);padding:0 7px;font-weight:700}
.pill i{color:var(--bg)}
.p-idle{--c:var(--axis)}
.p-done{--c:var(--aqua);--ci:var(--aqua)}
.bar{-webkit-mask:repeating-linear-gradient(90deg,#000 0 6px,transparent 6px 8px);mask:repeating-linear-gradient(90deg,#000 0 6px,transparent 6px 8px)}
.b-doing{background:var(--warn)}
.seg{background:var(--aqua)}.seg.live{background:var(--good)}
.legend i.lg-seg{--c:var(--aqua)}
.commit code{color:var(--series)}.task code{color:var(--idle)}
h2 a,h2{color:var(--series)}
.k-tool:before{color:var(--aqua)}
""",
    "phosphor": """
body{background:radial-gradient(ellipse at 50% 0,#07130a 0,#030603 70%) fixed}
.card{border:1px solid var(--axis);position:relative}
.card>h3:first-child,.sec>h3{color:var(--series);text-shadow:0 0 8px color-mix(in srgb,var(--series) 60%,transparent)}
.card>h3:first-child{position:absolute;top:-9px;left:10px;background:var(--bg);padding:0 8px;margin:0}
.card>h3:first-child:before{content:"┤ ";color:var(--axis)}
.card>h3:first-child:after{content:" ├";color:var(--axis)}
.card:has(>h3:first-child){padding-top:20px}
h2,.tile .v,.pct,.ring div{color:var(--series);text-shadow:0 0 10px color-mix(in srgb,var(--series) 45%,transparent)}
.tile .v small,.pct small,.ring div small{text-shadow:none}
.top{background:var(--bg);border-bottom:1px solid var(--axis);backdrop-filter:none;-webkit-backdrop-filter:none}
.pill:before{content:"[";color:var(--mute);margin-right:1px}
.pill:after{content:"]";color:var(--mute);margin-left:1px}
.p-done{--c:var(--good);--ci:var(--mute)}
.bar{-webkit-mask:repeating-linear-gradient(90deg,#000 0 6px,transparent 6px 8px);mask:repeating-linear-gradient(90deg,#000 0 6px,transparent 6px 8px)}
.b-doing{background:color-mix(in srgb,var(--series) 40%,var(--card))}
.seg{background:color-mix(in srgb,var(--series) 55%,var(--card))}
.legend i.lg-seg{--c:color-mix(in srgb,var(--series) 55%,var(--card))}
""",
}


def theme_css():
    """The palettes, then each family's rules under its class on <html> (.t-mono, ...)."""
    out = [":root{--mono:ui-monospace,\"JetBrains Mono\",\"SF Mono\",SFMono-Regular,Menlo,Consolas,\"DejaVu Sans Mono\",monospace;"
           + PALETTES[DEFAULT_THEME] + "}"]
    out += [f":root[data-theme={name}]{{{vars_}}}" for name, vars_ in PALETTES.items()]
    out.append(f"@media (prefers-color-scheme:light){{:root[data-theme=mono]{{{PALETTES['paper']}}}}}")
    for family, rules in FAMILIES.items():
        for rule in rules.split("}"):
            sel, _, body = rule.partition("{")
            if body.strip():
                out.append(",".join(f".t-{family} {x.strip()}" for x in sel.split(",")) + "{" + body.strip() + "}")
    return "\n".join(out)


CSS = theme_css() + CSS

JS = r"""(() => {
  const main = document.querySelector('main'), live = document.getElementById('live');
  document.documentElement.classList.add('js');
  const tail = () => document.querySelector('[data-tail]');
  const atBottom = () => innerHeight + scrollY >= document.body.scrollHeight - 60;
  try { const f = sessionStorage.getItem('f'); if (f) document.body.dataset.f = f; } catch (e) {}
  if (tail()) scrollTo(0, document.body.scrollHeight);

  let shown = main.innerHTML, busy = false, seen = '';
  function on() {
    busy = false;
    live.className = 'on';
    live.textContent = 'live · ' + new Date().toLocaleTimeString([], {hour12: false});
  }
  async function tick() {
    if (document.hidden || busy || main.hasAttribute('data-still')) return;
    busy = true;
    try {
      const r = await fetch(location.pathname, {cache: 'no-store', headers: seen ? {'X-Seen': seen} : {}});
      if (r.status !== 204 && !r.ok) throw 0;
      if (r.status === 204) return on();
      const doc = new DOMParser().parseFromString(await r.text(), 'text/html');
      const next = doc.querySelector('main');
      if (next && next.innerHTML !== shown) {
        const open = {}, stick = tail() && atBottom();
        main.querySelectorAll('details[id]').forEach(d => open[d.id] = d.open);
        main.innerHTML = shown = next.innerHTML;
        main.querySelectorAll('details[id]').forEach(d => { if (d.id in open) d.open = open[d.id]; });
        if (stick) scrollTo(0, document.body.scrollHeight);
        hide();
      }
      document.title = doc.title;
      const a = document.querySelector('link[rel=icon]'), b = doc.querySelector('link[rel=icon]');
      if (a && b && a.href !== b.href) a.href = b.href;
      seen = r.headers.get('X-Main') || '';
      on();
    } catch (e) {
      live.className = 'off';
      live.textContent = 'offline, retrying';
    }
    busy = false;
  }
  setInterval(tick, 4000);
  document.addEventListener('visibilitychange', tick);
  tick();

  // tooltips: the text is in data-tip (set with textContent, never as HTML)
  const tip = document.createElement('div');
  tip.id = 'tip';
  document.body.appendChild(tip);
  function hide() { tip.style.display = 'none'; }
  function show(e) {
    const t = e.target.closest && e.target.closest('[data-tip]');
    if (!t) return hide();
    tip.textContent = t.dataset.tip;
    tip.style.display = 'block';
    const w = tip.offsetWidth, h = tip.offsetHeight;
    tip.style.left = Math.max(6, Math.min(innerWidth - w - 6, e.clientX - w / 2)) + 'px';
    tip.style.top = (e.clientY - h - 14 < 6 ? e.clientY + 18 : e.clientY - h - 14) + 'px';
  }
  document.addEventListener('pointermove', show);
  document.addEventListener('pointerdown', show);
  document.addEventListener('scroll', hide, {passive: true});

  document.addEventListener('click', e => {
    const b = e.target.closest('.filters button');
    if (!b) return;
    document.body.dataset.f = b.dataset.f;
    try { sessionStorage.setItem('f', b.dataset.f); } catch (e) {}
  });
})();
"""


# ---------------------------------------------------------------- small pieces

def e(x):
    return html.escape(str(x), quote=True)


def pill(state, text=None):
    cls, glyph = STATES.get(state, ("idle", "◌"))
    return f"<span class='pill p-{cls}'><i>{glyph}</i>{e(text or state)}</span>"


def dur(seconds):
    s = max(0, int(seconds))
    if s < 3600:
        return f"{max(1, s // 60)}m"
    if s < DAY:
        return f"{s // 3600}h {(s % 3600) // 60:02d}m"
    return f"{s // DAY}d {(s % DAY) // 3600}h"


def clock(ts, span=0):
    return time.strftime("%a %H:%M" if span > 20 * 3600 else "%H:%M", time.localtime(ts))


def money(x):
    return f"${x:,.2f}" if x < 100 else f"${x:,.0f}"


def spend(p, day=False):
    """(label, amount, note) for a project's cost. Sessions on the plan are usage, not a bill."""
    cost, plan = (p["cost_24h"], p["cost_plan_24h"]) if day else (p["cost"], p["cost_plan"])
    if plan > 0 and plan >= cost - 0.005:
        return "Plan usage", money(cost), "at API prices, not a bill"
    return "Spend (est.)", money(cost), f"{money(plan)} of it plan usage, not a bill" if plan > 0 else ""


def has_team(p):
    """Whether a project has, or had, a worker team: agents of its own or a task list."""
    return bool(p["agents"] or counts(p)[2])


def counts(p):
    """(done, doing, total) tasks, zeros while there is no task list."""
    t = p["tasks"]
    if not t or "total" not in t:
        return 0, 0, 0
    return t["done"], sum(1 for i in t["items"] if i["status"] == "doing"), t["total"]


def attention(p, now):
    """What the human should know about, worst first: [(level, text)], level "bad" or "warn"."""
    out = []
    active = p["state"] in ("running", "stuck")
    if p["state"] == "stuck":
        why = next((a["detail"] for a in p["agents"] if a["state"] in ("backoff", "error") and a["detail"]), "")
        out.append(("bad", "Stuck: every agent is failing or waiting on one that is" + (f" ({why})" if why else "")
                    + ". Usually usage limits or a bad token."))
    for a in p["agents"]:
        if a["state"] == "missing" and active and p["docker_ok"]:
            out.append(("bad", f"Agent {a['id']} has no container."))
        elif a["state"] in ("error", "needs-login") or (a["state"] == "backoff" and p["state"] != "stuck"):
            out.append(("warn", f"Agent {a['id']}: {a['state']}" + (f" ({a['detail']})" if a["detail"] else "")))
        elif a["stale"]:
            out.append(("warn", f"Agent {a['id']} is running but has written nothing for {ago(a['last_activity'], now)}."))
        big = max([a["context"] or 0] + [s["context_peak"] for s in a["recent_sessions"][-3:]])
        if big >= BIG_CONTEXT and active:
            out.append(("warn", f"Agent {a['id']} has a session with {tokens(big)} tokens of context: "
                                "every step of a session that long costs several times more than in a fresh one."))
        if labstat.other_credential(a, p):
            was = {"plan": "the plan", "api": "the API key"}.get(a["auth"], "the credential it was started with")
            out.append(("warn", f"Agent {a['id']} still runs on {was}: it keeps it until the project is restarted."))
    if p["chat"] and p["chat"]["state"] == "needs-login":
        out.append(("warn", "The chat agent is not signed in" + (f" ({p['chat']['detail']})" if p["chat"]["detail"] else "") + "."))
    for s in p.get("services") or []:
        if s["state"] not in ("running", "unknown"):
            out.append(("bad", f"The service {s['name']} is not running" + (": it was killed for using more than its memory" if s["oom"] else "")
                        + f" (./lab service {p['name']} restart {s['name']})."))
        elif s["oom"] or s["restarts"]:
            out.append(("warn", f"The service {s['name']} ended by itself and was started again ({plural(s['restarts'], 'time')})"
                        + (", last time killed for using more than its memory." if s["oom"] else ".")))
    kills = ((p.get("chat") or {}).get("status") or {}).get("oom_kills")
    if kills:
        out.append(("warn", f"The chat agent's container reached its memory limit: {plural(kills, 'process')} killed since it started"
                    f" (./lab limits {p['name']}).".replace("processs", "processes")))
    hook = labstat.on_start_warning((p.get("chat") or {}).get("status"), p["name"], now) if p.get("chat") and p["chat"]["state"] != "stopped" else ""
    if hook:
        out.append(("warn", hook.strip().replace("WARNING start script: ", "The start script ", 1) + "."))
    heavy = labstat.steering_text((p.get("chat") or {}).get("status") or {})
    if heavy:
        out.append(("warn", f"The chat agent's own files have grown ({heavy}): ask it to run /tidy, which reports what is finished or outdated in them."))
    if p["workers"] and active and not p["auth"][p["auth"]["mode"]]:
        out.append(("bad", "No credential is stored for the workers (./lab auth status)."))
    if p["tasks"] and "error" in p["tasks"]:
        out.append(("warn", "tasks.json is not valid JSON."))
    if p["state"] == "running" and p["bootstrapped"] and p["commits"] and now - p["commits"][0]["time"] > STALL_SECONDS:
        out.append(("warn", f"No commits for {ago(p['commits'][0]['time'], now)}."))
    if p["pending_messages"]:
        out.append(("warn", f"{plural(p['pending_messages'], 'message')} from you not picked up yet."))
    if not p["docker_ok"]:
        out.append(("warn", "Docker isn't reachable from the dashboard, so agent states may be out of date."))
    return sorted(out, key=lambda x: x[0] != "bad")


def alerts_card(items, fold=99):
    """items: [(level, html)], worst first; those after the first "fold" are folded away."""
    if not items:
        return ""
    rows = [f"<div class='alert a-{lvl}'><i>{'✕' if lvl == 'bad' else '▲'}</i><div>{text}</div></div>" for lvl, text in items]
    more = f"<details id=d-alerts><summary>{len(rows) - fold} more</summary>{''.join(rows[fold:])}</details>" if len(rows) > fold else ""
    return f"<section class='card alerts'>{''.join(rows[:fold])}{more}</section>"


def progress_bar(p):
    done, doing, total = counts(p)
    if not total:
        return "<div class=bar><span class=b-todo style='flex:1'></span></div>"
    segs = [("done", done, "done"), ("doing", doing, "in progress"), ("todo", total - done - doing, "to do")]
    return "<div class=bar>" + "".join(
        f"<span class=b-{k} style='flex:{n}' data-tip='{n} {label}'></span>" for k, n, label in segs if n) + "</div>"


def step_path(points, key, t0, t1, ymax):
    """An SVG step line through history points in a 0-100 box, carried flat to the right edge."""
    span = max(1, t1 - t0)
    xy = [(round(100 * (h["time"] - t0) / span, 2), round(100 - 100 * h[key] / ymax, 2)) for h in points]
    return f"M{xy[0][0]} {xy[0][1]}" + "".join(f"H{x}V{y}" for x, y in xy[1:]) + "H100", xy


def history_window(p, now):
    """(points, start, end) for the burn-up, or None when there is nothing to draw yet."""
    h = p.get("history") or []
    if len(h) < 2 or not max(x["total"] for x in h):
        return None
    end = h[-1]["time"] if p["done"] else now
    return h, h[0]["time"], max(end, h[0]["time"] + 60)


def sparkline(p, now):
    w = history_window(p, now)
    if not w:
        return ""
    h, t0, t1 = w
    d, xy = step_path(h, "done", t0, t1, max(x["total"] for x in h))
    return (f"<svg class=spark viewBox='0 0 100 100' preserveAspectRatio=none role=img "
            f"aria-label='Tasks done over time' data-tip='Tasks done since {e(clock(t0, t1 - t0))}'>"
            f"<path class=area d='{d}V100H{xy[0][0]}Z'/><path d='{d}'/></svg>")


def eta_text(p):
    if p["done"]:
        return "finished"
    if p["state"] != "running" or p.get("eta_seconds") is None:
        return ""
    s = p["eta_seconds"]
    if s < 5400:
        return f"about {max(5, round(s / 300) * 5)}m left" if s else "wrapping up"
    return f"about {round(s / 3600)}h left" if s < 2 * DAY else f"about {round(s / DAY)} days left"


# ---------------------------------------------------------------- overview

def team_card(p, now):
    """A project's worker team: its progress, and what each of its agents does."""
    done, doing, total = counts(p)
    name = e(p["name"])
    h = [f"<section class=card><div class=row><h2><a href='/p/{name}'>{name}</a></h2>{pill(p['state'])}</div>"]
    if total:
        sub = f"{done} of {total} tasks" + (f" · {eta_text(p)}" if eta_text(p) else "")
        h.append(f"<div class=headline><div class=pct>{100 * done // total}%<small>{e(sub)}</small></div>"
                 f"{sparkline(p, now)}</div>")
    else:
        h.append(f"<div class=headline><div class=mute>{e(progress_text(p))}</div></div>")
    h.append(progress_bar(p))
    h.append("<div class=agents>")
    for a in p["agents"]:
        st = a["state"]
        badge = st + (f" {ago(a['since'], now)}" if st == "running" and a["since"] else "")
        doing_now = a["last_actions"][-1][1] if st == "running" and a["last_actions"] else a["detail"]
        if a["stale"]:
            doing_now = f"no output for {ago(a['last_activity'], now)}"
        h.append(f"<a class=agent href='/log/{name}/{a['id']}'><span class=who>#{a['id']} <span>{e(a['role'])}</span></span>"
                 f"<span class=now>{e(doing_now)}</span>{pill('backoff' if a['stale'] else st, badge)}</a>")
    h.append("</div>")
    last = f"last commit {ago(p['commits'][0]['time'], now)} ago" if p["commits"] else "no commits yet"
    label, amount, note = spend(p)
    h.append(f"<div class=foot><span>{plural(p['commit_count'], 'commit')} · {e(last)}</span>"
             f"<span class=num>{e(label.lower())} {amount}{e(', ' + note if note else '')} · 24h {money(p['cost_24h'])}</span></div></section>")
    return "".join(h)


# The chats of a project, from its status file. What a chat is about is told by its title and its
# subagents' short tasks. What was said in one is never read: this page has no password.

QUIET = 600        # a subagent that wrote nothing for this long may sit in a long command, or be gone
CHAT_ORDER = {"needs you": 0, "your turn": 1, "working": 2, "subagents working": 2, "background work": 3, "open": 4}


def chat_place(p):
    """(status file or None, whether what it says still holds) for a chat agent or an outside project."""
    if p["outside"]:
        return p["outside"], not p["outside"]["stale"]
    c = p["chat"] or {}
    st = c.get("status")
    return st, bool(st and not st["stale"] and c.get("state") == "running")


def sub_state(a, now):
    if a["finished"]:
        return "finished"
    return "quiet" if a["moved"] and now - a["moved"] >= QUIET else "working"


def chat_state(c, now):
    """(state for the pill, words). "your turn" is a chat whose last turn ended. It is not the human's when
    nothing was said in it, when a command it started still runs, or when a thread ended its turn by
    saying that there is nothing to tell; but the last two are, while a question waits for the answer
    (labchat.asks, a guess). After a day of silence it no longer counts as waiting for anyone."""
    if c["state"] == "waiting":
        return "backoff", "needs you"
    if c["state"] == "busy":
        return "running", "working"
    if any(sub_state(a, now) == "working" for a in c["agents"]):
        return "running", "subagents working"
    if c["state"] == "idle":
        if not c["active"]:
            return "quiet", "empty"
        if not c.get("asked") and (c.get("background") or c.get("silent")):
            return ("chat", "background work") if c.get("background") else ("quiet", "idle")
        return ("turn", "your turn") if now - (c["active"] or c["since"] or 0) < DAY else ("quiet", "idle")
    return "quiet", "open"


def known_chats(p):
    """The open chats of a project, or None when it is not known which are open: as read here
    (labchat.open_now), else as its status file tells them."""
    if p.get("open") is not None:
        return p["open"]
    st, holds = chat_place(p)
    return st["chats"] if holds else None


def unknown(p):
    """Whether chats may be open in a project that cannot be told here."""
    return known_chats(p) is None and bool(p["outside"] or (p["chat"] and p["chat"]["state"] == "running"))


def open_chats(p, now, asking=False):
    """The chats that are open as far as is known now, those that want the human first. asking: with the
    paused threads that asked the human something, for the app ends the process of one that waits long."""
    chats = (known_chats(p) or []) + ([c for c in p.get("paused") or [] if c["asked"]] if asking else [])
    return sorted(chats, key=lambda c: (CHAT_ORDER.get(chat_state(c, now)[1], 5), -(c["active"] or c["since"] or 0)))


def sub_row(a, now):
    state = sub_state(a, now)
    if state == "finished":
        when = f"finished {ago(a['moved'], now)} ago" + (f", took {dur(a['moved'] - a['started'])}" if a["started"] and a["moved"] else "")
    elif state == "quiet":
        when = f"nothing written for {ago(a['moved'], now)}"
    else:
        when = "working" + (f" for {dur(now - a['started'])}" if a["started"] else "")
    glyph = {"finished": "✓", "quiet": "◌", "working": "●"}[state]
    cls = {"finished": " end", "quiet": "", "working": " live"}[state]
    return (f"<div class='sub{cls}'><i>{glyph}</i><div><span>{e(a['task'] or a['role'])}</span>"
            f"<div class=when>{e(a['role'] + ' · ' if a['task'] else '')}{e(when)}</div></div></div>")


def read_links(p, c):
    """Under a chat: read it here, or go on with it in the Claude app."""
    links = []
    if not p["outside"] and labchat.SID_RE.fullmatch(c["id"]):
        links.append(f"<a href='/chat/{e(p['name'])}/{c['id']}'>read the chat →</a>")
    if c["url"]:
        links.append(f"<a href='{e(c['url'])}' target=_blank rel='noopener noreferrer'>open in Claude ↗</a>")
    return f"<div class=acts2>{''.join(links)}</div>" if links else ""


def reads():
    """Whether this request may be shown what was said in the chats (Handler.closed)."""
    return getattr(_request, "reads", False)


def opened_title(c, place=""):
    """A chat's title. The best one is in its transcript (a thread's own title, else the words it began
    with), and is text of the chat: it is shown where the chats may be read, and nowhere else."""
    said = labchat.best_name(place, c["id"]) if reads() else ""
    return short(labchat.mask(said), 100) or ("" if labchat.says_little(place, c["title"]) else c["title"]) or ("Chat opened " + time.strftime("%a %d %b, %H:%M", time.localtime(c["started"])) if c["started"] else "Untitled chat")


def chat_block(p, c, now):
    kind, words = chat_state(c, now)
    title = opened_title(c, p["name"])
    since = c["active"] or c["since"]
    when = f"working for {dur(now - c['since'])}" if words == "working" and c["since"] else f"last active {ago(since, now)} ago" if since else ""
    when = "paused, " + when if c.get("paused") else when
    inner = (f"<span class=row><b>{e(title)}</b>{pill(kind, words)}</span>"
             f"<span class=when>{e(when)}</span>")
    here = not p["outside"] and labchat.SID_RE.fullmatch(c["id"])
    head = (f"<a class=chead href='/chat/{e(p['name'])}/{c['id']}'>{inner}</a>" if here
            else f"<a class=chead href='{e(c['url'])}' target=_blank rel='noopener noreferrer'>{inner}</a>" if c["url"]
            else f"<div class=chead>{inner}</div>") + read_links(p, c)
    alive = [a for a in c["agents"] if not a["finished"]]
    ended = [a for a in c["agents"] if a["finished"]]
    rows = "".join(sub_row(a, now) for a in alive)
    if len(ended) > 2:
        rows += (f"<details id='d-{e(p['name'])}-{e(c['id'])}'><summary>{len(ended)} subagents finished in the last hour</summary>"
                 + "".join(sub_row(a, now) for a in ended) + "</details>")
    else:
        rows += "".join(sub_row(a, now) for a in ended)
    return f"<div class=chat>{head}{rows}</div>"


def chats_html(p, now, full=False):
    """Every open chat with its subagents under it, or a line that says why there are none to show."""
    st, holds = chat_place(p)
    c = p["chat"] or {}
    if not p["outside"] and c.get("state") != "running":
        return f"<p class='said mute'>{e(c.get('detail') or 'The chat agent is ' + str(c.get('state')) + '.')}</p>"
    if known_chats(p) is not None:
        chats = open_chats(p, now, True)
        return ("<div class=chats>" + "".join(chat_block(p, x, now) for x in chats) + "</div>" if chats else "<p class='said mute'>No chat open.</p>") + paused_html(p, now)
    # What is left when the chats are not told: a file that is old, or one from before they were listed.
    n = st["sessions"] if p["outside"] else c.get("sessions")
    bits = [f"{plural(n, 'chat')} open" if n is not None and (holds or not p["outside"]) else "Open chats not known"]
    if st and not holds:
        bits.append(f"last heard from {ago(st['written'], now)} ago")
    out = f"<p class='said mute'>{e(', '.join(bits))}. Whether they work or wait for you is not known.</p>"
    if holds and st["agents"]:
        out += "<div class=chats>" + "".join(sub_row({**a, "finished": False, "started": None, "moved": None}, now) for a in st["agents"]) + "</div>"
    for x in [] if p["outside"] else c.get("open_sessions") or []:
        url = x["url"] if re.fullmatch(r"https://claude\.ai/code/[A-Za-z0-9_]+", x["url"]) else ""
        out += chat_block(p, {"id": x["id"], "title": x["title"], "state": "", "started": None, "since": None, "active": None,
                              "url": url, "agents": []}, now)
    if full and not p["outside"]:
        out += ("<p class='mute small'>The lab reads which chats are open from the files Claude Code keeps in the agent's home, and from the "
                "machine's list of processes. One of the two is missing here.</p>")
    return out


def paused_html(p, now):
    """The threads that have no process now, folded: they are neither at work nor counted as open.
    Those that asked something stand among the open chats instead (open_chats)."""
    rest = [c for c in p.get("paused") or [] if not c["asked"]]
    rows = "".join(f"<a class=chead href='/chat/{e(p['name'])}/{c['id']}'><span class=row><b>{e(opened_title(c, p['name']))}</b>"
                   f"{pill('paused')}</span><span class=when>last active {e(ago(c['active'], now))} ago</span></a>" for c in rest)
    return (f"<div class=chat><details id='d-{e(p['name'])}-paused'><summary>{plural(len(rest), 'paused thread')}</summary>{rows}"
            "<p class='mute small'>Not running now: a message in the thread starts it again. One you closed in the Claude app can be among them for a day.</p>"
            "</details></div>") if rows else ""


def last_active(p):
    st, _ = chat_place(p)
    told = [c["active"] or 0 for c in known_chats(p) or (st or {}).get("chats") or []]
    return max([(p["chat"] or {}).get("last_activity") or 0] + told)


def is_quiet(p, now):
    """A project with a chat agent and nothing going on: no chat open, nothing wrong."""
    st, holds = chat_place(p)
    if p["chat"]["state"] == "stopped":
        return True
    chats = known_chats(p)
    return not chats and not p.get("paused") if chats is not None else bool(holds and st["sessions"] == 0)


def chat_card(p, now):
    st, holds = chat_place(p)
    name, c = e(p["name"]), p["chat"]
    badge = "" if c["state"] == "running" else pill(c["state"])
    h = [f"<section class=card><div class=row><h2><a href='/p/{name}'>{name}</a></h2>{badge}</div>"]
    if p.get("headline"):
        h.append(f"<p class=said>{e(p['headline'])}</p>")
    h.append(chats_html(p, now))
    h.append(f"<div class=acts2><a href='/chats/{name}'>all chats, also closed ones →</a></div>")
    foot = [f"last commit {ago(p['commits'][0]['time'], now)} ago" if p["commits"] else "no commits yet"]
    if st and st["unpushed"]:
        foot.append(f"{plural(st['unpushed'], 'commit')} not pushed")
    if has_team(p):
        foot.append(f"worker team: {p['state'] if p['agents'] and p['state'] != 'chat' else 'not running'}")
    return "".join(h) + f"<div class=foot>{''.join(f'<span>{e(x)}</span>' for x in foot)}</div></section>"


def quiet_row(p, now):
    seen = last_active(p)
    state = "stopped" if p["chat"]["state"] == "stopped" else "no chat open"
    return (f"<a class=quiet href='/p/{e(p['name'])}'><b>{e(p['name'])}</b><span class=when>"
            f"{e(f'active {ago(seen, now)} ago' if seen else 'never used')}</span>"
            f"<span class=when>{e(state)}{e(' · ' + p['headline']) if p.get('headline') else ''}</span></a>")


def told_text(st, now):
    return f"as of {ago(st['written'], now)} ago, stale" if st["stale"] else f"told {ago(st['written'], now)} ago"


def outside_card(p, now):
    """A project that lives outside the lab, drawn from its status file: nothing to open but its page."""
    st, name = p["outside"], e(p["name"])
    last = f"last commit {ago(p['commits'][0]['time'], now)} ago" if p["commits"] else "no commits told"
    return (f"<section class=card><div class=row><h2><a href='/p/{name}'>{name}</a></h2>"
            f"{pill('waiting' if st['stale'] else 'outside', 'stale' if st['stale'] else 'outside')}</div>"
            f"<p class=said>{e(st['headline'] or 'no headline')}</p>{chats_html(p, now)}"
            f"<div class=foot><span>{e(last)}</span><span class=num>{e(told_text(st, now))}</span></div></section>")


def html_outside(p, now):
    st, name = p["outside"], e(p["name"])
    facts = [("Commits", str(p["commit_count"]), f"last {ago(p['commits'][0]['time'], now)} ago" if p["commits"] else "none told"),
             ("Status file", ago(st["written"], now) + " ago", "stale: nothing newer arrived" if st["stale"] else "up to date")]
    if st["unpushed"]:
        facts.append(("Not pushed", str(st["unpushed"]), "commits"))
    body = (f"<div class='grid cols'><div class=stack><section class=card><div class=row><h2>{name}</h2>"
            f"{pill('waiting' if st['stale'] else 'outside', 'stale' if st['stale'] else 'outside')}</div>"
            f"<p class=said>{e(st['headline'] or 'No headline in its status file.')}</p>{chats_html(p, now, True)}"
            f"<div class=facts style='margin-top:14px'>{fact_cells(facts)}</div>"
            f"<p class='mute small'>This project lives outside the lab. The lab shows what its status file says and can do nothing to it.</p>"
            f"</section></div><div class=stack>" + repos_card(st, now) + commits_card(p, now) + "</div></div>")
    crumbs = f"<a href='/'><span class=logo></span>Agent Lab</a><span class=sep>/</span>{name}"
    return page(f"{p['name']} · Agent Lab", crumbs, body, 20)


def fact_cells(facts):
    return "".join(f"<div><div class=k>{e(k)}</div><div class=v>{e(v)}</div><div class=k>{e(sub)}</div></div>" for k, v, sub in facts)


def section(title, note=""):
    return f"<div class=sect><h2>{e(title)}</h2><span>{e(note)}</span></div>"


def server_chats(now):
    """The sessions on this machine itself, in the shape of a project, for what draws chats."""
    chats = labchat.open_now(labchat.SERVER, now)
    return {"name": labchat.SERVER, "outside": None, "chat": {"state": "running"}, "open": chats,
            "paused": labchat.paused(labchat.SERVER, chats, now) if chats is not None else []}


def not_counted(places):
    """A line under the totals for the places whose chats are not in them, or ""."""
    names = [f"<a class=lk href='/p/{e(p['name'])}'>{e(p['name'])}</a>" for p in places if unknown(p)]
    return f"<p class='mute small'>Not in these totals, because what their chats do is not known: {', '.join(names)}.</p>" if names else ""


def html_overview(projects, now, outside=()):
    notes = [(lvl, f"<b><a href='/p/{e(p['name'])}'>{e(p['name'])}</a></b> · {e(text)}")
             for p in projects for lvl, text in attention(p, now)]
    notes += [(lvl, f"<b><a href='/login'>logins</a></b> · {e(text)}") for lvl, text in login_notes(now)]
    notes.sort(key=lambda x: x[0] != "bad")
    server = server_chats(now)
    everywhere = [c for p in [*projects, *outside, server] for c in open_chats(p, now)]
    said = [chat_state(c, now)[1] for c in everywhere]
    turn = sum(chat_state(c, now)[1] in ("your turn", "needs you") for p in [*projects, *outside, server] for c in open_chats(p, now, True))
    subs = sum(sub_state(a, now) == "working" for c in everywhere for a in c["agents"])
    # Containers from before the chats were listed tell only how many subagents there are.
    subs += sum(len(chat_place(p)[0]["agents"]) for p in [*projects, *outside] if known_chats(p) is None and chat_place(p)[1])

    def tile(k, v, note):
        return f"<div class='card tile'><div class=k>{k}</div><div class=v>{v}</div><div class=s>{note}</div></div>"

    body = ["<div class='grid tiles'>", tile("Chats working", sum("working" in w for w in said), f"of {len(said)} open"),
            tile("Your turn", turn, "for you" if turn else "nothing waits"), tile("Subagents", subs, "working now"), "</div>",
            not_counted([*projects, *outside]),
            alerts_card(notes, fold=min(3, max(1, sum(lvl == "bad" for lvl, _ in notes))))]
    if not projects:
        body.append("<section class=card>No projects yet. Ask the control room to start one.</section>")
    chats = [p for p in projects if p["chat"]]
    busy = sorted((p for p in chats if not is_quiet(p, now)), key=lambda p: (not open_chats(p, now), -last_active(p), p["name"]))
    quiet = sorted((p for p in chats if is_quiet(p, now)), key=lambda p: (-last_active(p), p["name"]))
    if chats:
        body.append(section("Chats"))
        body.append("<div class='grid projects'>" + "".join(chat_card(p, now) for p in busy) + "</div>" if busy
                    else "<p class=mute>No chat is open in any project.</p>")
    if server["open"] or server["paused"]:
        body.append(f"<div class='grid projects'><section class=card><div class=row><h2><a href='/chats/{labchat.SERVER}'>lab server</a></h2></div>"
                    f"<p class=said>Chats on the machine itself, outside the projects</p>{chats_html(server, now)}</section></div>")
    body.append(f"<a class=logins href='/chats/{labchat.SERVER}'><span>Chats on the lab server →</span><span class=mute>the control room and others outside the projects</span></a>")
    if outside:
        body.append(section("Outside the lab") + "<div class='grid projects'>" + "".join(outside_card(p, now) for p in outside) + "</div>")
    if quiet:
        body.append(section("Quiet projects") + "".join(quiet_row(p, now) for p in quiet))
    rank = {"stuck": 0, "running": 1, "paused": 2, "stopped": 3, "done": 4}
    teams = sorted((p for p in projects if has_team(p) or not p["chat"]), key=lambda p: (rank.get(p["state"], 9), p["name"]))
    live = [p for p in teams if p["state"] in ("running", "stuck")]
    rest = [p for p in teams if p not in live]
    if live:
        agents = [a for p in live for a in p["agents"]]
        working = sum(1 for a in agents if a["state"] == "running" and not a["stale"])
        body.append(section("Worker teams", f"{working} of {plural(len(agents), 'agent')} working")
                    + "<div class='grid projects'>" + "".join(team_card(p, now) for p in live) + "</div>")
    if rest:
        body.append(f"<details class=fold id=d-teams><summary>{plural(len(rest), 'worker team')} not running</summary><div class='grid projects'>"
                    + "".join(team_card(p, now) for p in rest) + "</div></details>")
    return page("Agent Lab", "<span class=logo></span>Agent Lab", "".join(body), 20, notes)


# ---------------------------------------------------------------- the Claude logins

def login_notes(now):
    out = []
    for l in lablogin.logins(now):
        if l["state"] in ("soon", "anyday", "ended") or (l["state"] == "missing" and l["target"] == "agents"):
            what = "The lab server's Claude login" if l["target"] == "lab" else "The chat agents' Claude login"
            out.append(("bad" if l["state"] in ("ended", "missing") else "warn",
                        f"{what}: {lablogin.text(l)}. Sign in again under logins."))
    return out


def login_line(now):
    """The foot of every page: where to sign in again, and how long that can wait."""
    order = ("ended", "missing", "anyday", "soon", "unknown", "ok")
    l = min(lablogin.logins(now), key=lambda l: (order.index(l["state"]), l["ends"] or 0))
    who = "lab server" if l["target"] == "lab" else "chat agents"
    says = (f"good until {lablogin.date(l['ends'] - lablogin.EARLY)}" if l["state"] == "ok" else f"{who}: {lablogin.text(l)}")
    calm = l["state"] in ("ok", "unknown") or (l["state"] == "missing" and l["target"] == "lab")   # as login_notes
    warn = "" if calm else pill("error" if l["state"] in ("ended", "missing") else "backoff", "sign in again")
    return f"<a class=logins href='/login'><span>Claude logins →</span>{warn}<span class=mute>{e(says)}</span></a>"


TOKEN = rnd.token_urlsafe(32)   # in every form of /login: another site can send a form here, but cannot read this


def form(action, label, target="", inner=""):
    return (f"<form method=post action='/login/{action}' style='margin:12px 0 0'><input type=hidden name=token value='{TOKEN}'>"
            f"<input type=hidden name=target value='{e(target)}'>{inner}"
            f"<button style='font:inherit;padding:10px 14px'>{e(label)}</button></form>")


def html_login(now, refused="", said=""):
    body = []
    if said:
        body.append(f"<section class=card>{e(said)}</section>")
    if refused:
        body.append(f"<section class=card>Signing in is off here: {e(refused)}</section>")
    for l in lablogin.logins(now):
        t, s = l["target"], lablogin.current(l["target"])
        part = [f"<section class=card><h2>{e(l['what'][0].upper() + l['what'][1:])}</h2><p>{e(lablogin.text(l)[0].upper() + lablogin.text(l)[1:])}.</p>"]
        if refused:
            pass
        elif s and s.active():
            part.append(f"<p>1. <a href='{e(s.url)}' target=_blank rel='noopener noreferrer'>Open the sign-in page</a>, sign in, and copy the code it shows.</p>"
                        "<p>2. Paste the code here:</p>"
                        + form("code", "Finish", t, "<input name=code required autocomplete=off autocapitalize=off spellcheck=false "
                               "aria-label=Code style='font:inherit;font-size:16px;padding:10px;width:100%;box-sizing:border-box;margin-bottom:10px'>")
                        + form("cancel", "Cancel", t))
        else:
            if s and s.done:
                part.append("<p><b>Signed in.</b> " + ("The chat agents take it up by themselves, usually within a minute." if t == "agents"
                            else "If the control room does not come back in the Claude app, restart it below.") + "</p>")
            elif s and s.error:
                part.append(f"<p><b>Not signed in:</b> {e(s.error)}.</p>")
            part.append(form("start", "Sign in again", t))
            if t == "lab":
                part.append(form("control", "Restart the control room (closes its sessions)", t))
        body.append("".join(part) + "</section>")
    crumbs = "<a href='/'><span class=logo></span>Agent Lab</a><span class=sep>/</span><a href='/login'>logins</a>"
    return page("Logins", crumbs, "".join(body), 0)


# ---------------------------------------------------------------- project page

def chat_hero(p, now):
    """The top of a project with a chat agent: its headline, every open chat, and a few facts."""
    c, (st, _) = p["chat"], chat_place(p)
    seen = last_active(p)
    facts = [("Last active", f"{ago(seen, now)} ago" if seen else "never", "in any chat"),
             ("Commits", str(p["commit_count"]), f"last {ago(p['commits'][0]['time'], now)} ago" if p["commits"] else "none yet")]
    if st and st["unpushed"] is not None:
        facts.append(("Not pushed", plural(st["unpushed"], "commit"), plural(st["dirty"] or 0, "file") + " not committed"))
    if st:
        facts.append(("Told", f"{ago(st['written'], now)} ago", "stale" if st["stale"] else "about once a minute"))
    if c["model"]:
        facts.append(("Model", c["model"], "of new chats"))
    return (f"<section class=card><div class=row><h2>{e(p['name'])}</h2>{'' if c['state'] == 'running' else pill(c['state'])}</div>"
            + (f"<p class=said>{e(p['headline'])}</p>" if p.get("headline") else "") + chats_html(p, now, True)
            + f"<div class=acts2><a href='/chats/{e(p['name'])}'>all chats, also closed ones →</a></div>"
            + f"<div class=facts style='margin-top:14px'>{fact_cells(facts)}</div></section>")


def hero(p, now):
    done, doing, total = counts(p)
    pct = 100 * done // total if total else 0
    c = 2 * 3.14159 * 40
    ring = (f"<div class=ring><svg viewBox='0 0 96 96'><circle cx=48 cy=48 r=40 />"
            f"<circle class=fg cx=48 cy=48 r=40 stroke-dasharray='{c * pct / 100:.1f} {c:.1f}'"
            f"{'' if pct else ' stroke-opacity=0'}/></svg>"
            f"<div>{pct}%<small>{done} / {total}</small></div></div>" if total else
            f"<div class=ring><svg viewBox='0 0 96 96'><circle cx=48 cy=48 r=40 /></svg><div><small>{e(progress_text(p))}</small></div></div>")
    facts = []
    if total:
        rate = p.get("tasks_per_hour")
        facts.append(("Time left" if p["state"] == "running" else "Status",
                      (eta_text(p) or "no pace yet").replace(" left", "") if p["state"] == "running" else p["state"],
                      f"{rate:.1f} tasks/hour lately" if rate and p["state"] == "running" else f"{doing} in progress"))
    running = sum(1 for a in p["agents"] if a["state"] == "running")
    if p["agents"]:
        facts.append(("Agents", f"{running} of {len(p['agents'])} running", p["model"] or "default model"))
    facts.append(("Commits", f"{p['commit_count']}",
                  f"last {ago(p['commits'][0]['time'], now)} ago" if p["commits"] else "none yet"))
    label, amount, note = spend(p)
    facts.append((label, amount, note or f"{money(p['cost_24h'])} in the last 24h"))
    if p["created"]:
        facts.append(("Started", ago(p["created"], now) + " ago", time.strftime("%a %d %b, %H:%M", time.localtime(p["created"]))))
    return (f"<section class=card><div class=row><h2{' class=plain' if p['chat'] else ''}>{e('Worker team' if p['chat'] else p['name'])}</h2>{pill(p['state'])}</div>"
            f"<div class=hero style='margin-top:14px'>{ring}<div class=facts>{fact_cells(facts)}</div></div>{progress_bar(p)}</section>")


def burnup(p, now):
    w = history_window(p, now)
    if not w:
        return ""
    h, t0, t1 = w
    span = t1 - t0
    ymax = max(x["total"] for x in h)
    d_done, xy = step_path(h, "done", t0, t1, ymax)
    d_total, xy_total = step_path(h, "total", t0, t1, ymax)
    grid = "".join(f"<div class='gl{' base' if not v else ''}' style='bottom:{100 * v / ymax:.2f}%'><span>{v}</span></div>"
                   for v in sorted({0, ymax // 2, ymax}))
    hits = []
    for i, (x, y) in enumerate(xy):
        nxt = xy[i + 1][0] if i + 1 < len(xy) else 100
        if nxt - x < 0.05 and i + 1 < len(xy):
            continue
        tipx = f"{clock(h[i]['time'], span)}\n{h[i]['done']} of {h[i]['total']} tasks done"
        hits.append(f"<div class=hit style='left:{x}%;width:{max(0.3, nxt - x):.2f}%' data-tip='{e(tipx)}'>"
                    f"<b style='bottom:{100 - y:.2f}%'></b></div>")
    last = h[-1]
    end_done = f"<span class=endl style='bottom:{100 * last['done'] / ymax:.2f}%'>{last['done']}</span>"
    end_total = (f"<span class=endl style='bottom:{100 * last['total'] / ymax:.2f}%;color:var(--mute);font-weight:500'>"
                 f"{last['total']}</span>" if last["total"] - last["done"] > ymax * 0.12 else "")
    mid = t0 + span / 2
    return (f"<section class=card><h3>Tasks done over time</h3>"
            f"<div class=legend><span><i class=lg-line style='--c:var(--series)'></i>Done</span>"
            f"<span><i class=lg-line style='--c:var(--axis)'></i>Planned</span></div>"
            f"<div class=chart>{grid}<svg class=plot viewBox='0 0 100 100' preserveAspectRatio=none role=img "
            f"aria-label='Tasks done over time: {last['done']} of {last['total']}'>"
            f"<path class=area d='{d_done}V100H{xy[0][0]}Z'/><path class=total d='{d_total}'/><path d='{d_done}'/></svg>"
            f"{''.join(hits)}{end_done}{end_total}</div>"
            f"<div class=xax><span>{e(clock(t0, span))}</span><span>{e(clock(mid, span))}</span>"
            f"<span>{'now' if not p['done'] else e(clock(t1, span))}</span></div></section>")


def timeline(p, now):
    """The last day, one lane per agent: sessions as bars, commits as ticks under them."""
    t0 = now - DAY
    if p["created"] and p["created"] > t0:
        t0 = min(p["created"], now - 3600)
    span = now - t0

    def X(t):
        return max(0.0, min(100.0, 100 * (t - t0) / span))

    ticks = {}
    for c in p.get("activity") or []:
        m = re.fullmatch(r"(?:.*/)?agent-(\d+)", c["author"])
        ticks.setdefault(int(m.group(1)) if m else 0, []).append(c["time"])
    lanes = []
    for a in p["agents"]:
        segs = []
        for s in a["recent_sessions"]:
            if s["end"] < t0:
                continue
            what = "failed" if s["failed"] else "hit the time limit" if s["timeout"] else "finished"
            tip = (f"{s['kind']} session, {what}\n{clock(s['start'])} to {clock(s['end'])} · {dur(s['end'] - s['start'])}"
                   f"\nest. {money(s['cost'])}{' of plan usage' if s['auth'] == 'plan' else ''} · {session_text(s)}")
            segs.append(f"<div class='seg{' fail' if s['failed'] else ''}' style='left:{X(s['start']):.2f}%;"
                        f"width:{X(s['end']) - X(s['start']):.2f}%' data-tip='{e(tip)}'></div>")
        if a["state"] == "running" and a["since"]:
            tip = f"running now\nsince {clock(a['since'])} · {dur(now - a['since'])}"
            segs.append(f"<div class='seg live' style='left:{X(a['since']):.2f}%;width:{100 - X(a['since']):.2f}%' "
                        f"data-tip='{e(tip)}'></div>")
        marks = "".join(f"<i class=cm style='left:{X(t):.2f}%'></i>" for t in ticks.get(a["id"], []) if t >= t0)
        lanes.append(f"<div class=lane><div class=who><b>#{a['id']}</b> <span class=mute>{e(a['role'])}</span></div>"
                     f"<div class=track>{''.join(segs)}{marks}</div></div>")
    if any(t >= t0 for t in ticks.get(0, [])):
        marks = "".join(f"<i class=cm style='left:{X(t):.2f}%'></i>" for t in ticks[0] if t >= t0)
        lanes.append(f"<div class=lane><div class=who><b>you</b> <span class=mute>steer</span></div>"
                     f"<div class=track>{marks}</div></div>")
    if not lanes:
        return ""
    axis = "".join(f"<span>{'now' if i == 4 else e(clock(t0 + span * i / 4))}</span>" for i in range(5))
    title = "Last 24 hours" if span >= DAY - 1 else f"Since the start ({dur(span)})"
    return (f"<section class=card><h3>{title}</h3><div class=legend>"
            "<span><i class=lg-seg></i>Session</span><span><i style='--c:var(--good)'></i>Running now</span>"
            "<span><i style='--c:var(--bad)'></i>Failed</span><span><i class=tick style='--c:var(--ink)'></i>Commit</span></div>"
            f"{''.join(lanes)}<div class='xax tl-ax'>{axis}</div></section>")


def task_row(t):
    glyph = {"done": "✓", "doing": "●", "todo": "○"}[t["status"]]
    meta = " · ".join(x for x in (t["lock"], t["notes"]) if x)
    pri = f"<span class=chip>P{t['priority']}</span>" if t["priority"] is not None and t["status"] != "done" else "<span></span>"
    return (f"<div class='task t-{t['status']}'><span class=g>{glyph}</span><span class=tt>{e(t['title'] or t['id'])} "
            f"<code class=mute>{e(t['id'])}</code></span>{pri}"
            + (f"<div class=meta>{e(meta)}</div>" if meta else "") + "</div>")


def tasks_card(p):
    t = p["tasks"]
    if not t or "items" not in t:
        return ""
    by = {"doing": [], "todo": [], "done": []}
    for item in t["items"]:
        by[item["status"]].append(item)
    by["todo"].sort(key=lambda x: x["priority"] if x["priority"] is not None else 9)
    name = e(p["name"])
    h = ["<section class=card>"]
    if by["doing"]:
        h.append(f"<div class=sec><h3>In progress · {len(by['doing'])}</h3>" + "".join(map(task_row, by["doing"])) + "</div>")
    if by["todo"]:
        first, rest = by["todo"][:6], by["todo"][6:]
        h.append(f"<div class=sec><h3>Up next · {len(by['todo'])}</h3>" + "".join(map(task_row, first)))
        if rest:
            h.append(f"<details id='d-{name}-todo'><summary>{len(rest)} more</summary>" + "".join(map(task_row, rest)) + "</details>")
        h.append("</div>")
    if by["done"]:
        h.append(f"<div class=sec><h3>Done · {len(by['done'])}</h3><details id='d-{name}-done'><summary>Show finished tasks</summary>"
                 + "".join(map(task_row, by["done"])) + "</details></div>")
    h.append("</section>")
    return "".join(h)


def agents_card(p, now):
    name = e(p["name"])
    if not p["agents"]:
        return ""
    h = ["<section class=card><h3>Agents</h3>"]
    for a in p["agents"]:
        st = a["state"]
        badge = st + (f" {ago(a['since'], now)}" if st == "running" and a["since"] else "")
        meta = plural(a["sessions"], "session") + (f", {a['errors']} failed" if a["errors"] else "") + f" · est. {money(a['cost'])}"
        lines = []
        if a["stale"]:
            lines.append(f"<div class=k-error>no output for {e(ago(a['last_activity'], now))}</div>")
        if a["context"]:
            lines.append(f"<div>context now: {tokens(a['context'])} tokens</div>")
        elif a["last_session"]:
            lines.append(f"<div>last session: {e(session_text(a['last_session']))}</div>")
        if a["detail"] and st != "running":
            lines.append(f"<div>{e(a['detail'])}</div>")
        lines += [f"<div class=k-{e(k)}>{e(text)}</div>" for k, text in a["last_actions"][-3:]]
        h.append(f"<div class=acard><div class=row><span><b>#{a['id']}</b> {e(a['role'])} "
                 f"<span class='mute small'>· {e(meta)}</span></span>{pill('backoff' if a['stale'] else st, badge)}</div>"
                 f"<div class='acts mono'>{''.join(lines)}</div>"
                 f"<div class=small style='margin-top:4px'><a href='/log/{name}/{a['id']}' style='color:var(--series)'>Open log →</a></div></div>")
    h.append("</section>")
    return "".join(h)


def commits_card(p, now):
    if not p["commits"]:
        return ""
    rows = "".join(f"<div class=commit><code>{e(c['sha'])}</code><span>{e(short(c['subject'], 110))}</span>"
                   f"<span class=meta>{e(c['author'])} · {e(ago(c['time'], now))} ago</span></div>" for c in p["commits"])
    return f"<section class=card><h3>Latest commits</h3>{rows}</section>"


def repos_card(st, now):
    """A project with more than one repository: where each stands, from its status file."""
    if not st or not st["repos"]:
        return ""
    rows = "".join(f"<div class=commit><code>{e(path)}</code><span>{e(repo_text(r, now))}</span>"
                   f"<span class=meta>{e(short(r['commits'][0]['subject'], 90)) if r['commits'] else 'no commits'}</span></div>"
                   for path, r in [("repo", code_repo(st))] + [("repos/" + r["name"], r) for r in st["repos"]])
    return f"<section class=card><h3>Repositories</h3>{rows}</section>"


def messages_card(p):
    msgs = p.get("messages") or []
    if not msgs:
        return ""
    rows = "".join(f"<div class=msg><div class=row><span class='mute small'>{e(m['when'])}</span>"
                   f"{pill('done', 'handled') if m['handled'] else pill('backoff', 'waiting')}</div>{e(m['text'])}</div>"
                   for m in reversed(msgs))
    return f"<section class=card><h3>Your messages</h3>{rows}</section>"


def resources_card(p):
    tools, files, services = p.get("tools") or [], p.get("files") or [], p.get("services") or []
    if not tools and not files and not services and not p.get("limits"):
        return ""
    rows = ""
    for s in services:
        rows += "<div class=msg><b>Service</b> " + e(labstat.service_text(s, p["name"])[len("service "):]) + "</div>"
    if p.get("limits"):
        rows += "<div class=msg><b>Limits per agent container</b> " + e(p["limits"]) + "</div>"
    if tools:
        rows += "<div class=msg><b>Extra tools</b> " + ", ".join(e(t) for t in tools) + "</div>"
    if files:
        rows += "<div class=msg><b>Files in /files</b> " + ", ".join(e(f) for f in files) + "</div>"
    return f"<section class=card><h3>{'Services, tools and files' if services else 'Tools and files'}</h3>{rows}</section>"


def html_project(p, now):
    notes = [(lvl, e(text)) for lvl, text in attention(p, now)]
    name = e(p["name"])
    tail = (f"<section class=card><h3>NOTES.md</h3><details id='d-{name}-notes'><summary>Show the last lines</summary>"
            f"<pre>{e(p['notes_tail'])}</pre></details></section>" if p["notes_tail"] else "")
    body = (alerts_card(notes) + "<div class='grid cols'><div class=stack>" + (chat_hero(p, now) if p["chat"] else "")
            + (hero(p, now) + burnup(p, now) + timeline(p, now) + tasks_card(p) if has_team(p) or not p["chat"] else "") + "</div><div class=stack>" + agents_card(p, now) + resources_card(p) + messages_card(p)
            + repos_card((p["chat"] or {}).get("status"), now) + commits_card(p, now) + tail + "</div></div>")
    crumbs = f"<a href='/'><span class=logo></span>Agent Lab</a><span class=sep>/</span>{name}"
    return page(f"{p['name']} · Agent Lab", crumbs, body, 20, notes)


# ---------------------------------------------------------------- log page

def html_log(pdir, agent):
    lines = labstat.log_lines(pdir / "logs" / f"agent-{agent}", 400)
    rows = []
    for kind, text in lines:
        if kind == "file":
            m = re.match(r"(\d{4})(\d\d)(\d\d)-(\d\d)(\d\d)\d\d_(\w+)", text)
            label = f"Session · {m.group(3)}.{m.group(2)}. {m.group(4)}:{m.group(5)} UTC · from {m.group(6)}" if m else text
            rows.append(f"<div class=sess>{e(label)}</div>")
        elif kind == "tool" and ": " in text:
            tool, rest = text.split(": ", 1)
            rows.append(f"<div class='ln k-tool'><b>{e(tool)}</b> {e(rest)}</div>")
        else:
            rows.append(f"<div class='ln k-{e(kind)}'>{e(text)}</div>")
    filters = ("<div class=filters><button data-f=all>All</button><button data-f=say>Messages</button>"
               "<button data-f=tool>Tools</button><button data-f=error>Errors</button></div>")
    body = (f"{filters}<section class=card data-tail>{''.join(rows) or 'No sessions yet.'}</section>"
            "<div class='mute small' style='margin-top:10px'>Last two sessions, newest at the bottom. Follows along while you stay at the end.</div>")
    name = e(pdir.name)
    crumbs = (f"<a href='/'><span class=logo></span>Agent Lab</a><span class=sep>/</span><a href='/p/{name}'>{name}</a>"
              f"<span class=sep>/</span>agent {agent}")
    return page(f"agent {agent} · {pdir.name}", crumbs, body, 10)


# ---------------------------------------------------------------- the chats, to read (labchat.py)

def chat_crumbs(place, *more):
    name = "lab server" if place == labchat.SERVER else place
    links = [f"<a href='/'><span class=logo></span>Agent Lab</a>", f"<a href='/chats/{e(place)}'>{e(name)}</a>", *more]
    return "<span class=sep>/</span>".join(links)


def open_state(place, now):
    """{session: its chat} of what is open in a place or waits for the human; empty when that is not known."""
    d = labstat.project_dir(place)
    p = server_chats(now) if place == labchat.SERVER else info(d, now) if d else None
    return {c["id"]: c for c in open_chats(p, now, True)} if p and p["chat"] else {}


def stamp(ts):
    return time.strftime("%a %d %b, %H:%M", time.localtime(ts))


def writing(s, now):
    """Whether a session that nobody reports on is at work: a guess from its file."""
    return now - s["mtime"] < 90


def html_chats(place, now):
    base, _ = labchat.base_dir(place)
    every = labchat.sessions(place)
    told = open_state(place, now)
    rows = []
    for s in every[:labchat.LISTED]:
        seen = labchat.peek(base, s, place)
        if not seen:
            continue
        c = told.get(s["sid"])
        badge = pill(*chat_state(c, now)) if c else pill("running", "writing") if writing(s, now) else ""
        title = short(labchat.mask(labchat.best_name(place, s["sid"]) or seen[0]), 100) or (c and c["title"]) or "Untitled chat"
        rows.append(f"<a class=pick href='/chat/{e(place)}/{s['sid']}'><span class=row><b>{e(title)}</b>{badge}</span>"
                    f"<span class=when>last wrote {e(stamp(s['mtime']))}</span></a>")
    more = f"<p class='mute small'>The {labchat.LISTED} latest of {len(every)}.</p>" if len(every) > labchat.LISTED else ""
    body = ("<div class=read><section class=card><h3>Chats, the latest first</h3>"
            + ("".join(rows) or "<p class=mute>No chat has been kept here.</p>") + more + "</section></div>")
    return page("Chats · Agent Lab", chat_crumbs(place), body, 20)


FILTERS = ("<div class=filters><button data-f=all>All</button><button data-f=say>Messages</button><button data-f=tool>Tools</button>"
           "<button data-f=edit>Changes</button><button data-f=error>Errors</button></div>")
HIDES = ("<p class='mute small'>What looks like a key, token or password is shown as " + labchat.HIDDEN
         + ". That catches the usual forms, not every secret.</p>")


def html_silent(place, c, now):
    """A chat that is open and has no transcript yet: Claude Code writes the file with the first message."""
    title = short(labchat.mask(opened_title(c, place)), 140)
    link = f"<div class=acts2><a href='{e(c['url'])}' target=_blank rel='noopener noreferrer'>open in Claude ↗</a></div>" if c["url"] else ""
    body = (f"<div class=read data-chat><section class=card><div class=row><h2 class=plain>{e(title)}</h2>{pill(*chat_state(c, now))}</div>{link}"
            "<p class=mute>Nothing has been said in this chat yet. Its messages appear here by themselves.</p></section></div>")
    return page(title, chat_crumbs(place, "chat"), body, 10)


def html_chat(place, sid, agent, what, call, start, now):
    """A chat, or with "agent" one of its subagents: its entries, or with "what" its code changes, or
    one tool call in full. None when there is no such thing."""
    base, _ = labchat.base_dir(place)
    s = next((x for x in labchat.sessions(place) if x["sid"] == sid), None)
    if not s:
        c = None if agent or what else open_state(place, now).get(sid)
        return html_silent(place, c, now) if c else None
    subs = labchat.subagents(base, s["parts"], sid)
    a = next((x for x in subs if x["id"] == agent), None)
    if agent and not a:
        return None
    chat_url = f"/chat/{place}/{sid}"
    url = f"{chat_url}/agent/{agent}" if agent else chat_url
    c = open_state(place, now).get(sid)
    if a:
        live = not a["finished"] and now - a["moved"] < QUIET
    else:
        live = chat_state(c, now)[1] in ("working", "needs you") if c else writing(s, now)
    labchat.facts(base, s, place)
    chat_title = labchat.best_name(place, sid) or (opened_title(c, place) if c else "Untitled chat")
    with labchat.transcript(base, a["parts"] if a else (*s["parts"], sid + ".jsonl")) as (fd, tr):
        title = short(labchat.mask((a["task"] or a["role"]) if a else chat_title), 140)
        view = labchat.View(url, chat_url, fd, tr, subs, live)
        up = [f"<a href='{chat_url}'>{e(short(labchat.mask(chat_title), 40))}</a>"] if agent or what else ["chat"]
        if agent:
            up.append(f"<a href='{url}'>subagent</a>" if what else "subagent")
        if what == "tool":
            use = view.use(call)
            if not use:
                return None
            body = f"<div class=read>{view.tool(use, '', True)}{HIDES}</div>"
            return page("Tool call", chat_crumbs(place, *up, "tool"), body, 0)
        if what == "changes":
            files = view.changes()
            plus, minus = (sum(labchat.count(d)[k] for v in files.values() for _, d, _ in v) for k in (0, 1))
            h = [f"<div class=read><section class=card><h2 class=plain>{e(title)}</h2>"
                 f"<p>{plural(len(files), 'file')} changed <span class=pm><b class=plus>+{plus}</b> <b class=minus>−{minus}</b></span></p>"
                 "<p class='mute small'>Every change this " + ("subagent" if agent else "chat") + " made, in the order it was made, file by file. "
                 "What a later step or a command undid is still listed."
                 + (" Its subagents' changes are on their own pages." if subs and not agent else "") + "</p></section>"]
            for n, (path, made) in enumerate(files.items()):
                h.append(f"<section class=card><h3>{labchat.t(labchat.path_text(path))}</h3>")
                h += [labchat.diff_html(d, f"c-{n}-{i}", True, f"<span class=at>{e(stamp(at)) if at else ''}</span>") for i, (at, d, _) in enumerate(made)]
                h.append("</section>")
            return page("Code changes", chat_crumbs(place, *up, "changes"), "".join(h) + HIDES + "</div>", 0)
        total = len(tr.rows)
        newest = start is None
        first = max(0, total // labchat.PAGE - 1) * labchat.PAGE if newest else min(start, total) // labchat.PAGE * labchat.PAGE
        last = total if newest else min(total, first + labchat.PAGE)
        badge = (pill(*{"finished": ("done", "finished"), "quiet": ("quiet", "quiet"), "working": ("running", "working")}[sub_state(a, now)]) if a
                 else pill(*chat_state(c, now)) if c else pill("running", "writing") if live else "")
        links = [f"<a href='{url}/changes'>code changes →</a>"] if tr.edits else []
        link = (c and c["url"]) or (tr.link and "https://claude.ai/code/" + tr.link)
        if a:
            links.append(f"<a href='{chat_url}'>the chat that started it →</a>")
        elif link:
            links.append(f"<a href='{e(link)}' target=_blank rel='noopener noreferrer'>open in Claude ↗</a>")
        h = [f"<div class=read data-chat><section class=card><div class=row><h2 class=plain>{e(title)}</h2>{badge}</div>"]
        if a:
            h.append(f"<div class=when>subagent · {labchat.t(a['role'])}</div>")
        h.append(f"<div class=acts2>{''.join(links)}</div>")
        if subs and not a:
            h.append(f"<details id=d-subs><summary>{plural(len(subs), 'subagent')}</summary>" + "".join(
                f"<a class=pick href='{chat_url}/agent/{x['id']}'><b>{labchat.t(short(x['task'] or x['role'], 120))}</b><br><span class=when>"
                f"{labchat.t(short(x['role'], 40))} · {'finished' if x['finished'] else 'last wrote'} {e(stamp(x['moved']))}</span></a>" for x in subs) + "</details>")
        h.append("</section>" + FILTERS)
        if first:
            h.append(f"<a class=older href='{url}?from={first - labchat.PAGE}'>↑ earlier ({first} entries)</a>")
        h.append(view.entries(first, last, bool(a)) or "<p class=mute>Nothing to show yet.</p>")
        if last < total:
            nxt = first + labchat.PAGE
            h.append(f"<a class=older href='{url}{f'?from={nxt}' if nxt < (total // labchat.PAGE - 1) * labchat.PAGE else ''}'>↓ later ({total - last} entries)</a>")
        h.append(("<div data-tail class='mute small'>" + ("At work: this page follows along while you stay at the end." if live else "The end, for now.") + "</div>"
                  if newest else "") + HIDES + "</div>")
        return page(title, chat_crumbs(place, *up), "".join(h), 10 if newest else 0)


# ---------------------------------------------------------------- page shell and server

_request = threading.local()   # the theme of the request being answered (each request has its thread)


def theme_bg(theme):
    return re.search(r"--bg:(#\w+)", PALETTES[theme]).group(1)


def page(title, crumbs, body, refresh, notes=()):   # refresh 0: a page that must not change under a form
    colour = "#dc3c3d" if any(n[0] == "bad" for n in notes) else "#fbb315" if notes else "#0aac23"
    icon = quote(f"<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 16 16'><rect width='16' height='16' rx='4' "
                 f"fill='#191919'/><circle cx='8' cy='8' r='4' fill='{colour}'/></svg>")
    if notes:
        title = f"({len(notes)}) {title}"
    theme = getattr(_request, "theme", DEFAULT_THEME)
    if theme == "mono":   # the one theme that follows the system's light or dark setting
        bar = (f"<meta name=theme-color content='{theme_bg('paper')}' media='(prefers-color-scheme:light)'>"
               f"<meta name=theme-color content='{theme_bg('mono')}' media='(prefers-color-scheme:dark)'>")
    else:
        bar = f"<meta name=theme-color content='{theme_bg(theme)}'>"
    picker = "".join(f"<a href='?theme={t}'{' class=on aria-current=true' if t == theme else ''}>{t}</a>" for t in THEMES)
    return (f"<!doctype html><html lang=en data-theme={theme} class=t-{THEMES[theme]}><head><meta charset=utf-8>"
            f"<meta name=viewport content='width=device-width,initial-scale=1,viewport-fit=cover'>{bar}"
            f"<meta name=apple-mobile-web-app-capable content=yes><meta name=mobile-web-app-capable content=yes>"
            + (f"<noscript><meta http-equiv=refresh content={int(refresh)}></noscript>" if refresh else "") +
            f"<link rel=icon href=\"data:image/svg+xml,{icon}\"><title>{e(title)}</title><style>{CSS}</style></head>"
            f"<body><div class=top><div class=wrap><div class=crumbs>{crumbs}</div>"
            f"<span id=live>updated {time.strftime('%H:%M:%S')}</span></div></div>"
            f"<div class=wrap><main{'' if refresh else ' data-still'}>{body}</main>{login_line(time.time())}<nav class=themes aria-label=Theme><span>theme</span>{picker}</nav></div><script src='/app.js'></script></body></html>")


_cache, _cache_lock = {}, threading.Lock()


def info(pdir, now, ttl=2):
    """project_info, shared between the requests of a couple of seconds: every open page polls."""
    with _cache_lock:
        hit = _cache.get(pdir.name)
        if not hit or now - hit[0] > ttl:
            p = labstat.project_info(pdir, now, rich=True)
            hit = _cache[pdir.name] = (now, labchat.fill(p, now))
        return hit[1]


class Handler(BaseHTTPRequestHandler):
    server_version = "agent-lab"

    def closed(self, who="anyone who reaches it could sign in"):
        """Why /login and the chats are closed to this request, or "". The dashboard has no
        password: who reaches it may act and read. So it must listen on this machine only (a
        container could reach any other address), and be asked for under a name that a foreign
        web page cannot point here (DNS rebinding)."""
        if not getattr(self.server, "local", False):
            return f"the dashboard listens beyond this machine (LAB_DASHBOARD_BIND), where {who}."
        host = (urlparse("//" + self.headers.get("Host", "")).hostname or "").lower()
        own = (urlparse(os.environ.get("LAB_DASHBOARD_URL", "")).hostname or "").lower()
        try:
            known = bool(ipaddress.ip_address(host))
        except ValueError:
            known = host == "localhost" or host.endswith(".ts.net") or (own and host == own)
        return "" if known else f"set LAB_DASHBOARD_URL in lab.conf.local to this address ({host[:80]}) and restart the dashboard."

    def do_POST(self):
        _request.theme = DEFAULT_THEME
        self.close_connection = True
        try:
            size = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            size = -1
        if not 0 < size <= 8192:
            return self.send(400, "bad request", "text/plain")
        self.connection.settimeout(15)
        try:
            data = {k: v[0] for k, v in parse_qs(self.rfile.read(size).decode("ascii", "replace")).items()}
        except OSError:
            return None
        if self.closed() or not hmac.compare_digest(data.get("token", "").encode(), TOKEN.encode()):
            return self.send(403, html_login(time.time(), self.closed(), "This page was out of date: try again."), login=True)
        target, said = data.get("target", ""), ""
        if target not in lablogin.TARGETS:
            return self.send(400, "bad request", "text/plain")
        s = lablogin.current(target)
        try:
            if self.path == "/login/start":
                lablogin.start(target)
            elif self.path == "/login/code":
                if s and not s.code(data.get("code", "").strip()) and s.active():
                    said = "That does not look like the code: copy all of it."
            elif self.path == "/login/cancel":
                if s:
                    s.cancel()
            elif self.path == "/login/control" and target == "lab":
                said = ("The control room is restarting: open a new session in the Claude app in a moment." if lablogin.restart_control()
                        else "The control room is not running, so there was nothing to restart: ./lab control on the server starts it.")
            else:
                return self.send(404, "not found", "text/plain")
        except Exception as exc:
            return self.send(500, html_login(time.time(), "", f"That failed ({type(exc).__name__})."), login=True)
        if said:
            return self.send(200, html_login(time.time(), "", said), login=True)
        self.send_response(303)
        self.send_header("Location", "/login")
        self.send_header("Content-Length", "0")
        self.end_headers()

    def chat_page(self, path, query, now):
        """The pages under /chats and /chat: nothing of them where "closed" says so."""
        why = self.closed("the project containers could read every chat")
        if why:
            return self.send(403, page("Chats", "<a href='/'><span class=logo></span>Agent Lab</a>",
                                       f"<section class=card>Reading chats is off here: {e(why)}</section>", 0))
        m = re.fullmatch(r"/chats/(_server|[a-z0-9-]+)", path)
        if m and labchat.base_dir(m.group(1)):
            return self.send(200, html_chats(m.group(1), now))
        m = re.fullmatch(r"/chat/(_server|[a-z0-9-]+)/([0-9a-f-]{36})(?:/agent/([A-Za-z0-9_-]{1,80}))?(?:/(changes)|/(tool)/([A-Za-z0-9_-]{1,100}))?", path)
        if m and labchat.base_dir(m.group(1)) and labchat.SID_RE.fullmatch(m.group(2)):
            place, sid, agent, changes, tool, call = m.groups()
            start = re.fullmatch(r"from=(\d{1,9})", query)
            try:
                body = html_chat(place, sid, agent, changes or tool, call, int(start.group(1)) if start else None, now)
            except FileNotFoundError:
                body = None
            if body:
                return self.send(200, body)
        return self.send(404, page("Not found", "<a href='/'><span class=logo></span>Agent Lab</a>",
                                   "<section class=card>No such chat: it may have been deleted. <a href='/'>Back to the overview</a></section>", 0))

    def send(self, code, body, ctype="text/html; charset=utf-8", login=False):
        data = body.encode("utf-8", "replace")
        # A page that polls says which content it has: the same again costs it nothing.
        main = re.search(rb"<main.*</main>", data, re.S) if ctype.startswith("text/html") else None
        mark = hashlib.sha256(main.group(0)).hexdigest()[:32] if main else ""
        if code == 200 and mark and self.headers.get("X-Seen") == mark:
            self.send_response(204)
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            return
        zipped = len(data) > 2000 and "gzip" in self.headers.get("Accept-Encoding", "")
        if zipped:
            data = gzip.compress(data, 5)
        self.send_response(code)
        if mark:
            self.send_header("X-Main", mark)
        if zipped:
            self.send_header("Content-Encoding", "gzip")
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; script-src 'self'; "
                         "connect-src 'self'; img-src data:; base-uri 'none'; form-action " + ("'self'" if login else "'none'"))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        url = urlparse(self.path)
        path = url.path.rstrip("/") or "/"
        now = time.time()
        # The look is the viewer's choice, kept in a cookie: "?theme=<name>" on any page sets it.
        m = re.fullmatch(r"theme=([a-z]+)", url.query)
        if m and m.group(1) in THEMES:
            self.send_response(303)
            self.send_header("Location", quote(path))
            self.send_header("Set-Cookie", f"theme={m.group(1)}; Path=/; Max-Age=31536000; SameSite=Lax; HttpOnly")
            self.send_header("Content-Length", "0")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            return
        m = re.search(r"(?:^|;\s*)theme=([a-z]+)(?:;|$)", self.headers.get("Cookie", ""))
        _request.theme = m.group(1) if m and m.group(1) in THEMES else DEFAULT_THEME
        _request.reads = not self.closed()
        try:
            if path == "/":
                return self.send(200, html_overview([info(d, now) for d in labstat.project_dirs()], now, labstat.outside_infos(now)))
            if path == "/login":
                return self.send(200, html_login(now, self.closed()), login=True)
            if path.startswith(("/chats/", "/chat/")):
                return self.chat_page(path, url.query, now)
            if path == "/app.js":
                return self.send(200, JS, "text/javascript; charset=utf-8")
            if path == "/api/status":
                data = [info(d, now) for d in labstat.project_dirs()] + labstat.outside_infos(now)
                return self.send(200, json.dumps(data, indent=1), "application/json")
            m = re.fullmatch(r"/p/([a-z0-9-]+)", path)
            if m and labstat.project_dir(m.group(1)):
                return self.send(200, html_project(info(labstat.project_dir(m.group(1)), now), now))
            if m and labstat.outside_info(m.group(1), now):
                return self.send(200, html_outside(labstat.outside_info(m.group(1), now), now))
            m = re.fullmatch(r"/log/([a-z0-9-]+)/(\d{1,3})", path)
            if m and labstat.project_dir(m.group(1)):
                return self.send(200, html_log(labstat.project_dir(m.group(1)), int(m.group(2))))
            return self.send(404, page("Not found", "<a href='/'><span class=logo></span>Agent Lab</a>",
                                       "<section class=card>Nothing here. <a href='/'>Back to the overview</a></section>", 600))
        except Exception as exc:  # keep serving; show the error rather than a blank page
            return self.send(500, page("Error", "<a href='/'><span class=logo></span>Agent Lab</a>",
                                       f"<section class=card><pre>{e(exc)}</pre></section>", 30))

    def log_message(self, *args):
        pass


def serve(bind, port):
    if bind not in ("127.0.0.1", "localhost", "::1"):
        print(f"warning: dashboard listening on {bind}; make sure only your own devices can reach it "
              f"(Tailscale or your LAN), never the open internet.", file=sys.stderr)
    srv = ThreadingHTTPServer((bind, port), Handler)
    srv.local = bind in ("127.0.0.1", "localhost", "::1")
    threading.Thread(target=lablogin.watch, daemon=True).start()
    print(f"Agent Lab dashboard on http://{bind}:{port}/", file=sys.stderr)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
