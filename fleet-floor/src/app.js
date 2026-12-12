"use strict";
(function(){
var STATE="working", ROOM="builder", AGENT="claude";
/* BOX is the identity — the roster's box NAME, not a label derived from
   agent+role. Those coincide in the current fleet (claude-builder is both),
   which is exactly why deriving it survived this long: nothing in the roster
   format requires it, and when they diverge the console labels one box while
   its controls drive another. Set by drawCamCell (per tile) and focusUnit. */
var BOX="claude-builder";
function UNITID(u){return u.box||(u.agent+"-"+u.room);}
function UNIT(){return BOX;}
function ROLEWORD(){return ROOM;}

/* A phase angle derived from a string, so a per-unit animation can be offset
   by WHICH UNIT IT IS rather than by Math.random. Two boxes side by side then
   never blink in step, and the same box blinks the same way in two renders of
   the same commit — which is the property an asset map is made of. */
function strPhase(s){var h=2166136261;s=String(s);for(var i=0;i<s.length;i++){h^=s.charCodeAt(i);h=Math.imul(h,16777619);}return (h>>>0)/4294967296*6.283;}

/* ===================== GOD-VIEW FLOOR (the call grid) ===================== */
var VIEW="floor";
/* The page has two modes and decides between them at load, by asking the
   collector for a snapshot:

     served by `crew floor`  → /api/fleet answers → LIVE, real telemetry, real
                               operator controls (crew reads and drives every
                               box from the host over `box exec`)
     opened as a local file  → the fetch fails → DEMO, the placeholder fleet
                               below, controls shown but disabled

   That keeps the property the prototype was built on — one self-contained
   index.html you can just open — while making the served copy a real console.
   Nothing below is a fallback for missing live fields: a served page renders
   only what the boxes actually reported. */
var LIVE=false;
var ROSTER=[];
/* alertOf UNIT — the one word this unit needs shouted on the grid, or "".
   Order is severity, not alphabetical: a box that has stopped answering pings
   is a worse fact than a stuck lock, and a stuck lock is worse than a dead
   credential, because each one makes the next impossible to act on.

   UNREACHABLE is the COLLECTOR's verdict, read off `ping.wedged`, never a
   count this page compares itself. It used to be the miss count against a
   constant of this page's own with 3 baked into it, while the collector
   wedges at `CREW_FLOOR_PING_FAILS` —
   2 in this repo's own suite — so the badge and the control that escalates
   on the same fact could disagree, and did (#486). There is deliberately no
   threshold constant left in this file to drift again. */
function alertData(d){
  if(d.ping&&d.ping.wedged)return "UNREACHABLE";
  if(d.lock&&d.lock.stuck)return "STUCK";
  if(d.authfail&&d.authfail.length)return "AUTH";
  if(d.limited)return "LIMITED";
  return "";
}
function alertOf(u){
  if(!LIVE)return "";
  return alertData(dataOf(UNITID(u),u.room));
}
/* stoppedWord DATA — why this box is not ticking, or "" if nobody stopped it.
   SILENT is an alarm: "this box should be ticking and is not". #189 taught the
   COLLECTOR to rank paused, disarmed and silent apart, and it does — but it
   gives all three the same state:"offline" (server/floor.py), deliberately,
   because they share a colour. The page then keyed every label off that one
   value, so a fleet nobody had armed read as a fleet-wide alarm and the word
   an operator most needs to trust became the word they learn to ignore
   (#203).

   Paused outranks disarmed for the same reason the collector's note does:
   pausing comments the tick line out, so a paused box IS disarmed (`wire:
   paused implies disarmed`, test/floor/units.sh) — and "the operator did this, the
   console undoes it" is the more useful sentence than "nothing is armed".

   "" for a genuinely silent box, and for every DEMO unit: reserving the alarm
   is the whole point, and the art-preview toggles set a state with no unit
   behind it. */
function stoppedWord(d){
  if(!LIVE||!d)return "";
  return d.paused?"PAUSED":d.disarmed?"DISARMED":"";
}
/* fleetState UNIT — the HUD vocabulary for one roster member. The collector's
   state deliberately keeps every non-ticking box under `offline`; this is the
   one client-side split both the counter tiles and their filter chips consume.
   Keeping dataOf() here also keeps paused/disarmed out of the live ROSTER
   projection, where those fields do not exist. */
function fleetStateData(u,d){
  /* THE STATE WORD DECIDES FIRST, and nothing below it may outrank the
     `offline` split (#611 round 5). `lock.stuck` and `authfail` are published
     unconditionally by the collector — `stuck_verdict` runs for every unit and
     `authfail` is filled straight off probe meta — while the collector's own
     ladder ranks paused/disarmed/SILENT ABOVE both. So an `offline` box
     carrying either fact is not a corner, it is what the elif-chain produces,
     and a guard that answered before this dispatch counted a wedged SILENT box
     as `working` and an authfail SILENT box as `idle`. That is #203 from the
     other side: the tile that exists to notice something stopped went quiet
     about the box that stopped. Under-spending the alarm costs what
     over-spending it cost — the word an operator learns not to trust. */
  if(u.state==="working")return "working";
  if(u.state==="suppressed")return "suppressed";
  /* Asleep (#875): the host tick stopped an idle member and starts it when its
     board has work — 0.1.4's "the box sleeps". Its own word, never SILENT. */
  if(u.state==="asleep")return "asleep";
  /* Held (#898): the operator's own stop, pause or unhire — never SILENT. */
  if(u.state==="held")return "held";
  if(u.state==="offline")return stoppedWord(d)?"disarmed":"silent";
  /* Past the dispatch, this is the `idle` cell `applyFleet` normalised a
     working unit with no current-session object into — the only path either
     fact was ever meant to speak on. A stuck lock is the deliberate
     exception the collector and the alert ladder both call working/STUCK. */
  if(LIVE&&d&&d.lock&&d.lock.stuck)return "working";
  /* One sentence for LIMITED, and `populateDash` reads the same one for the
     console: an AUTH-blocked box is badged AUTH by the alert ladder, so the
     tile and the chip must not be the last readers still calling it limited. */
  return LIVE&&d&&d.limited&&!(d.authfail&&d.authfail.length)?"limited":"idle";
}
function fleetState(u){
  return fleetStateData(u,dataOf(UNITID(u),u.room));
}
/* fleetCounts() — the roster split four ways instead of three. The fourth
   bucket is exactly stoppedWord above, so the page never invents a category
   /api/fleet does not already carry, and `silent` counts only what the alarm
   is for. Shared by the header's stage counts and the HUD tiles: two counters
   that disagreed about what SILENT means would be worse than one that was
   wrong. */
function fleetCounts(){
  var c={working:0,idle:0,asleep:0,held:0,suppressed:0,limited:0,disarmed:0,silent:0};
  ROSTER.forEach(function(u){c[fleetState(u)]++;});
  return c;
}
function syncToggles(){
  var un=document.getElementById("un");if(!un)return;
  [].forEach.call(un.querySelectorAll("button"),function(b){b.classList.toggle("on",b.dataset.a===AGENT);});
  [].forEach.call(document.getElementById("rm").querySelectorAll("button"),function(b){b.classList.toggle("on",b.dataset.r===ROOM);});
  [].forEach.call(document.getElementById("stg").querySelectorAll("button"),function(b){b.className=(b.dataset.s===STATE?"on "+(STATE==="working"?"w":STATE==="offline"?"o":""):"");});
}
/* The scenes are routes (#930): a Cell is #/m/<box>, the Call is #/. Entering
   one navigates, and the route does the work, so a reload, a pasted link and
   the back button land where the operator was. */
function focusUnit(i){var u=ROSTER[i];if(!u)return;nav("#/m/"+encodeURIComponent(UNITID(u)));}
function toFloor(){nav("#/");}
function focusUnitRaw(i){var u=ROSTER[i];document.body.classList.remove("msgopen");AGENT=u.agent;ROOM=u.room;STATE=u.state;BOX=UNITID(u);VIEW="room";syncToggles();refreshChrome();sceneClass();populateDash();}
function toFloorRaw(){VIEW="floor";sceneClass();buildOps();syncEmptyFloor();}

/* ---- fleet data + command-center HUD ---- */
/* A member is drawn by its ROLE, never by its vendor (#932, doc 09 §1): the
   role picks the glyph and the colour everywhere the HUD names a member; the
   vendor is plain text on its card ("claude · opus"). A member whose roster
   line names no single role (multi-role, unknown) takes the neutral "?". */
var ROLE_LOOK={triage:["◇","#c98bff"],builder:["⚒","#ffa94d"],reviewer:["◎","#5fd6ff"],
  planner:["◆","#ffb050"],sentinel:["◉","#ff5a4a"],mechanic:["⚙","#3cff64"]};
var REPONAMES=["ceremony","cast","box","rig","incubator","crew"];
var REPOC={ceremony:"#e0913d",cast:"#3fb0e6",box:"#7bc86a",rig:"#e0664a",incubator:"#a884ff",crew:"#e6c34a"};
var dataCache={};
function roleOf(u){if(!u)return "";if(u.role!==undefined)return u.role||"";var r=String(u.room||"").split(",");return r.length===1?r[0]:"";}
function ROLECOL(u){var l=ROLE_LOOK[roleOf(u)];return l?l[1]:"#8aa0b8";}
function ROLEGLYPH(u){var l=ROLE_LOOK[roleOf(u)];return l?l[0]:"?";}
function hexA(h,a){h=h.replace("#","");return "rgba("+parseInt(h.substr(0,2),16)+","+parseInt(h.substr(2,2),16)+","+parseInt(h.substr(4,2),16)+","+a+")";}
function pad2(n){return (n<10?"0":"")+n;}
/* #758 — the wall-clock HH:MM of the store's last ok pull, in the viewer's
   zone; "—" when the stamp is missing or unreadable. */
function storedClock(iso){var t=iso?new Date(iso):null;if(!t||isNaN(t.getTime()))return "—";return pad2(t.getHours())+":"+pad2(t.getMinutes());}
function ri2(a,b){return a+Math.floor(Math.random()*(b-a+1));}
function kindOf(room){return room==="builder"?"build":room==="reviewer"?"review":"triage";}
function outcomeFor(k){return k==="build"?["opened PR","pushed fixups","needs-human","resumed"][ri2(0,3)]:k==="review"?["approved","changes-requested","commented"][ri2(0,2)]:["labeled ready","routed to builder","marked blocked","ruling posted"][ri2(0,3)];}
function queueRepo(q,fallback){
  var item=(q||[]).find(function(x){return x&&x.repo;});
  return item?item.repo:fallback;
}
function queueChip(q){
  var repo=q.repo;
  return '<span class="qc" style="border-color:'+(REPOC[repo]||"#3a4a60")+'">'+(repo?esc(repo)+' ':"")+(/^\d+$/.test(q.key)?"#":"")+esc(q.key)+'</span>';
}
function fmtDur(s){if(s===null||s===undefined)return "—";s=Math.max(0,Math.floor(s));var h=Math.floor(s/3600),m=Math.floor((s%3600)/60),ss=s%60;return h?(h+"h "+pad2(m)+"m"):(m?(m+"m "+pad2(ss)+"s"):(ss+"s"));}
function sessionRc(s){return s.rc===null||s.rc===undefined?"-":s.rc;}
function sessionClass(s){return s.out==="TERMINAL"?"terminal":s.rc===null||s.rc===undefined||s.rc?"cr":s.acted==="no"?"noop":"ok";}
/* peak_rss= arrives in KiB and is absent whenever the engine did not measure
   the session (#473). Absent is not zero: `!k` renders the same em dash the
   other unmeasured rows use, so a box whose kernel reports no VmHWM reads as
   "no figure" and never as a session that used no memory. */
function fmtKiB(k){if(!k)return "—";return k>=1048576?(k/1048576).toFixed(1)+"G":k>=1024?Math.round(k/1024)+"M":k+"K";}
/* #483 D1 — the box vitals record as (label, text) rows.

   THIS FUNCTION IS HALF OF A CONTRACT WITH cli/crew. The acceptance criterion
   is that this page and `crew status` render the same record and CANNOT
   disagree, and the only way two readers in two languages hold that is if the
   strings themselves are pinned rather than each side owning a phrase-book.
   So the labels and the text are byte-for-byte what cli/crew's
   `vitals_rows()` emits, and fleet-floor/test/cli.sh drives ONE captured
   record through both and asserts the outputs are identical. Change a word
   here and that test reds until the other reader says the same word.

   Figures stay in the MiB the probe measured. A prettier `5.8 GiB` here
   against `5948 MiB` there would be exactly the disagreement the criterion
   forbids, dressed as a courtesy.

   A row is emitted only when every field it needs is on the record. D6 is
   per-field degradation, so a box that could not read `free` is missing the
   memory row entirely rather than carrying a row of dashes — which reads as a
   measurement of nothing rather than as an absence. */
function boxVitalsRows(v){
  if(!v)return [];
  var f=v.fields||{},s=v.series||[],rows=[];
  function has(){for(var i=0;i<arguments.length;i++)if(f[arguments[i]]===undefined)return false;return true;}
  if(has("cores"))rows.push(["Cores",f.cores+(has("load1")?" · load1 "+f.load1:"")]);
  if(has("mem_total_mb","mem_avail_mb"))
    rows.push(["Memory",f.mem_avail_mb+" of "+f.mem_total_mb+" MiB available"
      +(has("mem_shared_mb")?" · "+f.mem_shared_mb+" MiB shared":"")]);
  if(has("disk_total_mb","disk_used_mb","disk_pct"))
    rows.push(["Disk",f.disk_used_mb+" of "+f.disk_total_mb+" MiB used · "+f.disk_pct+"%"]);
  /* Always both numbers, never a derived "swap is fine". The pair IS the
     finding: 0 active beside 12288 configured is a swapfile holding a quarter
     of the disk and doing nothing, and either number alone looks explicable. */
  if(has("swap_active_mb","swap_configured_mb"))
    rows.push(["Swap",f.swap_active_mb+" MiB active of "+f.swap_configured_mb+" MiB configured"]);
  /* D5 — the backfilled series, so the disk history starts where the box did.
     Purely historical: the live reading is the Disk row directly above, and
     splicing the two into one arrow would put a figure measured this second
     at the end of a series read out of a log. */
  if(s.length)rows.push(["Disk since",s[0].ts+" · "
    +(s.length>1?s[0].pct+"% → "+s[s.length-1].pct+"%":s[0].pct+"%")
    +" over "+s.length+" boot reading"+(s.length===1?"":"s")]);
  if(has("platform"))rows.push(["Platform",f.platform+(has("os")?" · "+f.os:"")]);
  /* One row each, and the text is the record's own — see units.py's
     _vitals_finding. A finding this page reworded would be a finding an
     operator could not grep the log for. */
  (v.findings||[]).forEach(function(x){rows.push(["Finding",x]);});
  return rows;
}
function tickHealthWindow(s){return s%86400===0?(s/86400)+"d":s%3600===0?(s/3600)+"h":s+"s";}
function tickHealthDuration(s){return s>=86400?Math.floor(s/86400)+"d "+Math.floor((s%86400)/3600)+"h":s>=3600?Math.floor(s/3600)+"h "+Math.floor((s%3600)/60)+"m":s>=60?Math.floor(s/60)+"m":s+"s";}
function tickHealthRows(h){
  if(!h)return [];
  var w=tickHealthWindow(h.window),rows=[];
  rows.push(["Last tick ("+w+" window)",h.last_tick_age===null?"unknown":tickHealthDuration(h.last_tick_age)+" ago"]);
  rows.push(["Busy ticks ("+w+" window)",h.ticks?String(h.busy)+"/"+h.ticks+" ("+(100*h.busy/h.ticks).toFixed(1)+"%)":"unknown"]);
  (h.kinds||[]).forEach(function(k){
    var holds=Object.keys(k.holds||{}).map(function(reason){return reason+":"+k.holds[reason];}).join(", ")||"none";
    rows.push([k.kind+" skips/holds ("+w+" window)",k.skips+" skips · "+holds]);
    rows.push([k.kind+" outcome streak ("+w+" window)",k.outcome?k.outcome+" ×"+k.streak:"unknown"]);
  });
  return rows;
}
function genData(room){var kind=kindOf(room),qn=ri2(2,6),q=[];for(var k=0;k<qn;k++)q.push({repo:REPONAMES[ri2(0,5)],key:ri2(11,148)});
  var sess=[],ago=ri2(1,5),cap=kind==="triage"?2400:7200;for(var s=0;s<11;s++){var rc=Math.random()<0.12?1:0;sess.push({ago:ago,kind:kind,rc:rc,dur:ri2(45,cap),out:rc?"aborted (budget)":outcomeFor(kind),peak:ri2(180000,2600000)});ago+=ri2(4,11);}
  var durs=sess.map(function(x){return x.dur;}),ok=sess.filter(function(x){return !x.rc;}).length;
  var spark=[];for(var sp=0;sp<22;sp++)spark.push(0.14+Math.random()*0.86);
  var nowS=Math.floor(Date.now()/1000),cur={key:(kind==="triage"?"board":REPONAMES[ri2(0,5)]+"#"+ri2(11,148)),start:nowS-ri2(20,Math.min(cap,5200))};
  return {kind:kind,queue:q,sessions:sess,up:{h:ri2(1,71),m:ri2(0,59)},repo:queueRepo(q,"crew"),spark:spark,
    longest:Math.max.apply(null,durs),avg:Math.round(durs.reduce(function(a,b){return a+b;},0)/durs.length),success:Math.round(100*ok/sess.length),today:ri2(8,46),cur:cur};}
function fleetMetric(){var lb=0,lr=0,lt=0,all=[];ROSTER.forEach(function(u){var d=dataOf(UNITID(u),u.room);all=all.concat(d.sessions.map(function(s){return s.dur;}));if(u.room==="builder")lb=Math.max(lb,d.longest);else if(u.room==="reviewer")lr=Math.max(lr,d.longest);else lt=Math.max(lt,d.longest);});return {build:lb,review:lr,triage:lt,avg:all.length?Math.round(all.reduce(function(a,b){return a+b;},0)/all.length):0};}
function dataOf(box,room){if(!dataCache[box])dataCache[box]=LIVE?emptyData(room||ROOM):genData(room||ROOM);return dataCache[box];}
function emptyData(room){return {kind:kindOf(room),queue:[],sessions:[],up:{h:0,m:0},repo:"",spark:[],longest:0,avg:0,success:0,today:0,cur:null,live:true,gh:"unknown",vendor:"unknown",engine:"",integrity:"",cron:{ok:false,last:null,age:null},note:"",paused:false,disarmed:false,box:"",logs:[],ping:null,lock:{held:null,stuck:false,ceiling:null,bound:null},authfail:[],limited:null,floorEvents:[],limitDropped:null,vitals:null,tickHealth:null};}

/* ===================== LIVE MODE (collector at /api, see server/floor.py) =====================
   The collector polls every box from the operator host over `box exec` and
   serves the result here; operator actions POST back and are applied the same
   way. The boxes still initiate nothing and run nothing extra — the host's
   existing control channel does both halves. */
var LIVEMETA=null, POLL_MS=15000, seenSess={};
/* When the snapshot on screen was received. The stuck timer counts from the
   lock age the box reported PLUS the time since we heard it, so the readout
   keeps advancing between polls instead of freezing at a stale number and
   then jumping a minute. */
var LASTPOLL=Date.now();
/* Absolute, credential-free. An operator who bookmarks the page as
   http://user:pass@host:port/ leaves credentials in the document URL, and a
   relative fetch inherits them — which the browser then refuses to construct a
   Request from, silently stranding the page in DEMO. location.origin drops
   them. */
/* Live repo strings are FULL owner/repo names — repos.txt holds
   "heavy-duty/ceremony", and the duty log's `attention: $repo#$num` carries the
   owner too. Prefixing the org unconditionally produced
   github.com/heavy-duty/heavy-duty%2Fcrew on every live unit. Encode per path
   segment so a slash stays a slash. */
function repoURL(repo){
  var parts=String(repo).split("/").filter(Boolean).map(encodeURIComponent);
  if(parts.length<2)parts=["heavy-duty"].concat(parts);
  return "https://github.com/"+parts.join("/");
}
/* Two pages run this HUD (#932):
     the world  `/`         (index.html: window.FLEETWORLD is set before this
                             script) — the world, not the URL, says which fleet
                             the HUD is on, the building or the member
                             selected, so FLEET_ID moves with the selection
                             through window.FLOORAPP below ("" is the host:
                             every project fleet at once);
     the phone  `/phone/`   (phone/index.html: window.FLOORPHONE) — its own
                             simple app, fleets → members → member; the fleet
                             is `?f=<id>` in its own URL, read once, so another
                             fleet is another page and two tabs share nothing.
   Every API path is that fleet's (`/f/<id>/api/…`) except the host's own. */
var WORLDPAGE=!!window.FLEETWORLD, PHONEPAGE=!!window.FLOORPHONE;
var FLEET_ID=PHONEPAGE?((/^[a-z][a-z0-9-]{0,29}$/.exec(new URLSearchParams(location.search).get("f")||"")||[])[0]||""):"";
function apiURL(path){
  var base=(location.origin&&location.origin!=="null"?location.origin:"");
  /* The fleets list, the engine's App (#864), and Needs you, spend, the
     sentinel, pressure and the planner (#935-#948) are the host's, not a fleet's:
     asked of the front, whatever building the HUD is on (#932). */
  if(FLEET_ID&&/^\/api\//.test(path)&&!/^\/api\/(fleets|engine|queue|spend|sentinel|pressure|flow|planner)(\/|\?|$)/.test(path))base+="/f/"+FLEET_ID;
  return base+path;
}
/* No request waits forever (round 11): a command's longest server path is a
   restart's stop and start at the action timeout each, and a fleet action
   runs its boxes eight at a time, so it is given fifteen minutes and its
   expiry is said as "may still be running", never "failed"; a read is given
   a minute. On the deadline the request is
   aborted, the promise rejects, and act() releases the control it held. */
var API_CMD_TIMEOUT_MS=900000, API_READ_TIMEOUT_MS=60000;
function api(path,opts){
  opts=Object.assign({},opts||{});
  var ctl=(typeof AbortController!=="undefined")?new AbortController():null,timer=null;
  if(ctl&&!opts.signal){
    opts.signal=ctl.signal;
    timer=setTimeout(function(){ctl.abort();},opts.method==="POST"?API_CMD_TIMEOUT_MS:API_READ_TIMEOUT_MS);
  }
  return apiFetch(path,opts).then(function(j){if(timer)clearTimeout(timer);return j;},function(e){if(timer)clearTimeout(timer);throw e;});
}
function apiFetch(path,opts){return fetch(apiURL(path),opts||{}).then(function(r){
  if(r.status===401){throw new Error("unauthorized");}
  /* A partly-failed fleet action answers 500 with the per-box detail in the
     body. Throwing on !ok would discard exactly the part worth showing and
     leave the operator with a bare status code. */
  return r.json().then(function(j){
    /* `j.refused` rides beside `j.results` for the same reason: a refused
       restart (409, #486) carries the operator's next step in its body, and
       throwing would replace that sentence with a status code. */
    if(!r.ok&&!(j&&(j.results||j.refused)))throw new Error((j&&j.error)||("HTTP "+r.status));
    return j;
  },function(){throw new Error("HTTP "+r.status);});});}
/* Server unit -> the record every panel already reads, so nothing downstream
   has to know which mode it is in. */
function liveData(u){
  var d=emptyData(u.room);
  d.box=u.box;d.queue=u.queue||[];d.sessions=u.sessions||[];d.up=u.up||{h:0,m:0};
  d.repo=queueRepo(d.queue,u.repo||"");d.spark=(u.spark&&u.spark.length?u.spark:[]);d.longest=u.longest||0;
  d.avg=u.avg||0;d.success=u.success||0;d.today=u.today||0;d.cur=u.cur||null;
  d.gh=u.gh;d.vendor=u.vendor;d.engine=u.engine||"";d.cron=u.cron||d.cron;
  /* #159's verdict about that stamp. Defaulted to "" like the fields below,
     and for the same reason: a collector older than this field reports none,
     and "not known" must render as no mark at all — never as `current`, which
     would be the one wrong answer, and never as a crash mid-draw. */
  d.integrity=u.integrity||"";
  /* The ping tier and the flow-reported credential state. Defaulted rather
     than assigned straight through: a collector older than these fields, or a
     unit built from the error path, must render as "not known" and never as a
     missing-property crash mid-draw. */
  d.ping=u.ping||null;d.lock=u.lock||{held:null,stuck:false,ceiling:null,bound:null};
  /* #483 — the box vitals record, parsed by the collector off the same
     duty.log line `crew status` reads. `null` on a collector older than the
     field AND on a box whose engine is older than the probe, which is the
     same rendering either way: the section is omitted rather than drawn with
     dashes in it, because a row of em-dashes reads as a box that answered and
     had nothing to say. */
  d.vitals=u.vitals||null;
  d.tickHealth=u.tick_health||null;
  d.suppression=u.suppression||{active:false,age:null,kind:"",key:""};
  d.authfail=u.authfail||[];
  d.limited=u.limited||null;d.floorEvents=u.floor_events||[];
  d.limitDropped=u.limit_dropped===undefined?null:u.limit_dropped;
  d.note=u.note||"";d.paused=!!u.paused;d.logs=u.logs||[];d.repos=u.repos||[];
  /* #758 — WHERE the record came from. "stored" is a box that did not answer,
     served from the host's store with the time of its last ok pull; the panel
     marks it so an old reading is never taken for a fresh one. A collector
     older than the field sends none, which renders as no mark. */
  d.source=u.source||"";d.storedAt=u.stored_at||null;
  /* #189 gave the collector this flag and nothing here read it, so every
     deliberately-stopped box came through as a bare state:"offline" and got
     shouted at as SILENT (#203). Defaulted like the fields above: a collector
     older than #189 reports no `disarmed` at all, and "not known" must render
     as "not disarmed", never as a crash mid-draw. */
  d.disarmed=!!u.disarmed;
  if(d.cur&&d.cur.kind)d.kind=d.cur.kind;
  return d;
}
/* DECLARED — how many boxes the fleet roster names, which is exactly
   /api/fleet's length. ROSTER.length is how many get a console, and since #204
   those are two different numbers: the grid draws what is DEPLOYED, the count
   keeps saying what is DECLARED, and neither reader has to guess the other. */
var DECLARED=0;
/* deployed UNIT — does this roster member get a console?
   Reads the collector's `hired` verdict and nothing else. The engine string is
   deliberately NOT consulted here: it is empty for a never-created box, a
   stopped box, an unreachable box and an unhired one, and only two of those
   four are hidden. That inference is the defect #308 fixes in `crew status`,
   and the whole point of the collector publishing a verdict is that this page
   never has to repeat it (#204).

   Hidden: `no` — the box does not exist, or it answered and reported no
   engine. Kept: `yes`, and `unknown` — stopped and unreachable boxes, whose
   hired state cannot be measured while they are in that state. Hiding the
   unreachable one would drop the hired-and-gone-dark box, which is the single
   thing this page most exists to show, so "cannot tell" keeps the console.

   A collector older than #204 sends no `hired` at all. That is `undefined`,
   not `"no"`, so it is kept — the same fail-safe direction as `disarmed`
   above: an unknown field renders as "nothing to hide", never as a fleet that
   silently empties itself against a stale server. */
function deployed(u){return !u||u.hired!=="no";}
function applyFleet(snap){
  if(!snap||!snap.units)return;
  if(!snap.units.length){
    /* A well-formed answer with no boxes is a FACT, not a failed poll. Falling
       back to DEMO here would show an operator a floor full of plausible
       placeholder boxes while a real collector sat behind it reporting an
       empty roster. Once live, though, an empty poll keeps the last snapshot
       rather than blanking a fleet that was there a second ago. */
    if(!LIVE){LIVE=true;LIVEMETA=snap;ROSTER=[];dataCache={};DECLARED=0;goLive();
      buildTiles();buildOps();syncEmptyFloor();pageOnPoll();
      setStatus("collector reports an empty fleet — check the resolved fleet roster",true);}
    return;
  }
  LIVEMETA=snap;
  var first=!LIVE;LIVE=true;LASTPOLL=Date.now();
  var roster=[],cache={};
  DECLARED=snap.units.length;
  snap.units.forEach(function(u){
    /* working means "a session is open"; without one the cell has nothing to
       count up from, so it is standby however the probe was labelled. */
    var st=(u.state==="working"&&!u.cur)?"idle":u.state;
    /* Cached for EVERY roster member, hidden or not: the cache is keyed by box
       and read by the counts below, and a hidden box still contributes its
       facts to them. Only the grid is filtered. */
    cache[u.box]=liveData(u);
    if(deployed(u))roster.push({agent:u.agent,room:u.room,state:st,box:u.box,note:u.note||""});
  });
  ROSTER=roster;dataCache=cache;
  if(first)goLive();
  /* After the roster: a page or Cell address read before the first poll is
     taken again here, and it must find its member on the grid (#930). */
  pageOnPoll();
  /* Keep the operator's current focus pinned across polls rather than snapping
     the view back to the floor every 15 seconds. */
  var me=ROSTER.filter(function(u){return UNITID(u)===BOX;})[0];
  if(me){STATE=me.state;AGENT=me.agent;ROOM=me.room;}
  else if(VIEW==="room"){
    /* The roster is re-read every poll, so the box an operator is standing in
       can be removed, renamed, or `crew new`-ed away underneath them. Pinning
       the focus across polls is deliberate, but pinning it to something that
       no longer exists renders a plausible, quiet, entirely fictional console
       — the phantom-box twin of a frozen fleet that looks calm. Say so and go
       back to the floor, which is the only view that is still true. */
    var gone=BOX;
    /* Two ways to lose the box you are standing in, and they want different
       sentences. Removed from the roster is the phantom-box case above. Still
       declared but no longer deployed is the #204 filter closing a console the
       operator has open — the box torn down and re-created empty, or an engine
       removed by hand — and telling them it left the fleet would be false. */
    var still=snap.units.filter(function(u){return u.box===gone;})[0];
    toFloor();
    setStatus(still
      ? gone+" is not hired — returned to the floor"
      : gone+" is no longer in the fleet — returned to the floor",true);
    buildTiles();buildOps();syncEmptyFloor();
    return;
  }
  buildTiles();buildOps();syncToggles();refreshChrome();syncEmptyFloor();
  if(VIEW==="room")populateDash();
  liveTicker(snap);
}

/* Real duty.log events only: each poll emits the SESSION lines that are new
   since the last one, so the ticker is evidence rather than atmosphere. */
function liveTicker(snap){
  var s=document.getElementById("stream");if(!s)return;
  var fresh=[],next={},primed=seenSess.__primed;
  snap.units.forEach(function(u){
    (u.sessions||[]).slice(0,6).forEach(function(x){
      var id=u.box+"|"+x.kind+"|"+x.key+"|"+x.dur+"|"+x.out+"|"+x.acted;
      next[id]=1;
      if(seenSess[id]||!primed)return;
      var state=x.acted==="no"?" no-op":"";
      var tail=x.reply?" — "+x.reply:"";
      fresh.push({u:u,msg:"SESSION END kind="+x.kind+" key="+x.key+" rc="+sessionRc(x)+" outcome="+x.out+" acted="+x.acted+state+tail,rc:x.rc,unknown:x.rc===null||x.rc===undefined,noop:x.acted==="no",ago:x.ago});
    });
    if(u.cur){
      var cid=u.box+"|open|"+u.cur.kind+"|"+u.cur.key+"|"+u.cur.start;
      next[cid]=1;
      if(!seenSess[cid]&&primed)fresh.push({u:u,msg:"SESSION START kind="+u.cur.kind+" key="+u.cur.key,rc:0});
    }
  });
  /* Carry only the ids still in this snapshot. duty.log is append-only, so an
     id that has aged out of the window cannot come back and be re-emitted —
     which keeps the dedup set bounded on a page left open for days. */
  if(!primed){
    /* The first poll: the last few sessions the fleet already carries, at
       their own times, so the feed starts with what just happened. */
    var hist=[];snap.units.forEach(function(u){(u.sessions||[]).slice(0,4).forEach(function(x){hist.push({u:u,x:x});});});
    hist.sort(function(a,b){return (b.x.ago||0)-(a.x.ago||0);});
    hist.slice(-6).forEach(function(h){var x=h.x;
      fresh.push({u:h.u,msg:"SESSION END kind="+x.kind+" key="+x.key+" rc="+sessionRc(x)+" outcome="+x.out+(x.reply?" — "+x.reply:""),rc:x.rc,unknown:x.rc===null||x.rc===undefined,noop:x.acted==="no",ago:x.ago,hist:true});});
  }
  next.__primed=1;seenSess=next;
  fresh.sort(function(a,b){return (b.ago||0)-(a.ago||0);});
  fresh.forEach(function(f){
    var el=document.createElement("div");el.className="l";
    var m=esc(f.msg);
    m=f.rc||f.unknown?m.replace(/rc=(?:\d+|-)/,'<span class="cr">rc='+(f.unknown?'-':f.rc)+'</span>'):(f.noop?m.replace(/(acted=no no-op)/,'<span class="noop">$1</span>'):m.replace(/(outcome=.*)$/,'<span class="ok">$1</span>'));
    el.innerHTML='<span class="tt">'+(f.hist?(f.ago?f.ago+"m ago":"now"):clockStr())+'</span><span class="u" style="color:'+ROLECOL(f.u)+'">'+esc(f.u.box)+'</span><span class="m">'+m+'</span>';
    s.appendChild(el);
  });
  while(s.childNodes.length>30)s.removeChild(s.firstChild);
  if(fresh.length)s.scrollTop=s.scrollHeight;
}
/* A live page whose collector has died keeps rendering the last snapshot, and
   a frozen fleet looks exactly like a calm one — the same trap the engine's
   own "silence = dead" rule exists to close, one level up. After two missed
   polls the page says so instead of quietly showing yesterday's news. */
var pollFails=0, STALE_AFTER=2;
function pollFleet(){
  /* Opened from disk there is nothing to poll, and asking anyway just prints a
     CORS failure in the console of a page that is working exactly as intended. */
  if(location.protocol==="file:")return;
  /* The world's host level is every project fleet at once: the world hands that roster over itself. */
  if(WORLDPAGE&&!FLEET_ID){var hs=window.FLEETWORLD.hostSnapshot&&window.FLEETWORLD.hostSnapshot();if(hs){pollFails=0;setStale(false);applyFleet(hs);}return;}
  api("/api/fleet").then(function(snap){
    pollFails=0;setStale(false);applyFleet(snap);
  }).catch(function(e){
    if(String(e.message)==="unauthorized")return setStatus("unauthorized — reload and sign in",true);
    /* Never went live at all: no collector, so DEMO is the honest state and
       there is nothing stale about it. */
    if(!LIVE)return;
    if(++pollFails>=STALE_AFTER)setStale(true,e.message);
  });
}
function setStale(on,why){
  var badges=document.querySelectorAll(".demo-badge");
  [].forEach.call(badges,function(b){
    b.classList.toggle("stale",!!on);
    if(on){b.textContent="◈ STALE";b.title="The collector stopped answering — this is the last snapshot, not the current fleet.";}
    else if(LIVE){b.textContent="◈ LIVE";b.title="Live telemetry — every box polled from the operator host over 'box exec'.";}
  });
  if(WORLDPAGE&&window.FLEETWORLD.badges)window.FLEETWORLD.badges();
  if(on)setStatus("collector unreachable — frozen at "+((LIVEMETA&&LIVEMETA.generated)||"?")+(why?" ("+why+")":""),true);
}
function setStatus(msg,bad){
  var el=document.getElementById("livestat");if(!el)return;
  el.textContent=msg;el.style.color=bad?"#ff5147":"#5fce9b";
}
/* One-time flip of everything the DEMO build deliberately nailed shut. */
function goLive(){
  [].forEach.call(document.querySelectorAll(".demo-badge"),function(b){
    b.textContent="◈ LIVE";b.classList.add("live");
    b.title="Live telemetry — every box polled from the operator host over 'box exec'.";
  });
  /* the world's demo sandbox answers the same requests: its badges say so (#932) */
  if(WORLDPAGE&&window.FLEETWORLD.badges)window.FLEETWORLD.badges();
  ["g-start","g-stop","g-wake","g-reg","g-roster","g-creds","g-up","g-down","a-pause","a-restart","c-send"].forEach(function(id){
    var e=document.getElementById(id);if(e){e.classList.remove("woff");e.title=e.dataset.hint||"";}
  });
  var cin=document.getElementById("c-in");
  if(cin){cin.disabled=false;cin.classList.remove("woff");cin.placeholder="Send a prompt to the agent…";}
  var s=document.getElementById("stream");if(s)s.innerHTML="";
  loadFleets();pollJobs();
}
/* Operator actions (#39). Every one is applied by the host with `box exec`,
   `box down`, `box start` or — for a guest that can no longer schedule its own
   shutdown — `box incus <box> -- stop --force` (#486); the reply carries
   per-box rc so a refused or failed action is reported instead of being
   animated as success, and a `step` naming which of those paths it took. */
/* cmdSay ACTION RESULTS — the status line for an action that SUCCEEDED.
   An action that escalated says so after the fact, not only in the confirm
   before it: `restart ok` alone hides that this guest was killed where it
   stood rather than asked to stop, and this line is the one place an operator
   looks afterwards (#486). Read off the reply's own `step` — the collector's
   record of the path it took — never re-derived from the fleet's state here,
   which is the mistake this round fixed one function over. Silent for
   `force-stop` itself, where the verb the operator fired is the disclosure. */
function forcedBoxes(action,results){
  /* `&& x.ok`: a force stop that itself FAILED did not kill anything, and the
     failed row is already named in the error text. Inert on the success path,
     where every row is ok by construction. */
  return action==="force-stop"?[]:(results||[]).filter(function(x){return x.step==="force-stop"&&x.ok;}).map(function(x){return x.box;});
}
function cmdSay(action,results){
  var forced=forcedBoxes(action,results);
  return action+" ok"+(forced.length?" — force-stopped "+forced.join(", "):"");
}
/* ...and the same disclosure when the action FAILED. A restart that force-
   stopped and then could not start the box rendered `restart FAILED — box:
   …` with no word that the guest had already been killed: mute in exactly the
   case the disclosure exists for, and the case where an operator most needs
   to know the session is gone rather than merely interrupted. */
function cmdSayFail(action,results,why){
  var forced=forcedBoxes(action,results);
  return action+" FAILED — "+(forced.length?"force-stopped "+forced.join(", ")+", then ":"")+why;
}
function cmd(action,extra){
  var body=Object.assign({action:action},extra||{});
  setStatus(action+"…",false);
  return api("/api/command",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify(body)})
    .then(function(r){
      /* Strict false, not falsy: a not-created roster box reports ok:null
         (inventory drift, not a refusal, #77) and must not read as a box that
         needs a look. Only ok===false is a box that was there and refused. */
      var bad=(r.results||[]).filter(function(x){return x.ok===false;});
      /* Name the box that refused. On a fleet-wide action "start-all FAILED"
         alone tells the operator nothing about which box needs a look. */
      var why=bad.length?(bad[0].box+": "+bad[0].out+(bad.length>1?" (+"+(bad.length-1)+" more)":"")):(r.error||"?");
      /* REFUSED is not FAILED. The collector answers 409 when what the operator
         confirmed and what the box is now have come apart (#486): nothing ran,
         so saying the action failed would describe a host that was never
         touched. The sentence the collector wrote is the whole message — it
         names which way the box moved and that nothing was done — and the
         pollFleet() below reloads the verdict, so the next click confirms the
         path that is true now. */
      setStatus(r.refused?(action+" refused — "+(r.error||"?")):(r.ok?cmdSay(action,r.results):cmdSayFail(action,r.results,why)),!r.ok);
      pollFleet();
      return r;
    })
    /* A deadline is not a verdict (round 12): a fleet action on a large fleet
       can outlast any number picked here, and the collector is still doing
       it. Said as that — /api/actions keeps showing it while it runs. */
    .catch(function(e){
      var late=!!(e&&e.name==="AbortError");
      if(late)setStatus(action+": no answer within "+Math.round(API_CMD_TIMEOUT_MS/60000)+" min — it may still be running on the collector (shown here while it is)",true);
      else setStatus(action+" failed: "+e.message,true);
      /* The reason travels back to the caller as well (#870): a page says a
         refusal beside the control that made it, where it is read. */
      return {ok:false,failed:true,late:late,
              error:late?"no answer within "+Math.round(API_CMD_TIMEOUT_MS/60000)+" min — it may still be running":String((e&&e.message)||e||"failed")};
    });
}
/* ---- Actions in flight (#766) -------------------------------------------------
   One model for every control that changes something. A key names what an
   action holds — "fleet", "box:<name>", "ov:roster", "ov:reg" — and while it is
   held the controls that would act on the same thing are DISABLED (dimmed,
   not-allowed), the one doing the work SPINS, and the status line counts its
   seconds and names its step. Two sources, merged: what THIS tab asked for
   (INFL.local, set before the request leaves) and what the collector is doing
   for anyone (INFL.server, /api/actions — another tab, another operator). The
   collector refuses a second action on a held box or fleet `409 busy` either
   way; this is what keeps the button from offering it. */
var INFL={local:{},server:{boxes:{},fleet:null},last:0};
var ACT_BTN={"start-all":"g-start","stop-all":"g-stop","wake-silent":"g-wake",
  "pause":"a-pause","resume":"a-pause","restart":"a-restart","message":"c-send"};
function inflightOf(key){
  if(INFL.local[key])return INFL.local[key];
  if(key==="fleet")return INFL.server.fleet||null;
  if(key.indexOf("box:")===0)return (INFL.server.boxes||{})[key.slice(4)]||null;
  return null;
}
function boxBusy(box){
  /* A box the FLEET action is on right now is held for it too — the collector
     claims each box while its own call runs, and says so in `boxes`. */
  return inflightOf("box:"+box);
}
function busyWhat(e){return e.action+(e.step?" ("+e.step+")":"");}
function act(key,action,extra){
  var held=inflightOf(key);
  if(held){
    setStatus((key==="fleet"?"the fleet":key.replace(/^(box|ov):/,""))+" is busy: "+busyWhat(held)+" — wait for it to finish",true);
    return Promise.resolve(null);
  }
  INFL.local[key]={action:action,since:Date.now()/1000,step:"",box:(extra&&extra.box)||""};
  applyBusy();pollActions();
  /* The finished action's own result line (cmd() wrote it) stays readable for
     a few seconds before another action's counter may take the line back. */
  var clear=function(){delete INFL.local[key];INFL.hold=Date.now()+5000;applyBusy();};
  return cmd(action,extra).then(function(r){clear();return r;},function(e){clear();throw e;});
}
function setBusy(el,disabled,spinning){
  if(!el)return;
  el.disabled=!!disabled;
  el.classList.toggle("busy",!!spinning);
  if(spinning)el.setAttribute("aria-busy","true");else el.removeAttribute("aria-busy");
}
/* ---- One action control (#900) ----------------------------------------------
   Every page control that fires a floor action DECLARES it — data-act (the
   action), data-scope (what it holds: "box:<name>", "fleet", "ov:pool") and,
   for a control whose action flips with the member's state, data-act-also —
   and this one binder gives each the same three behaviours, so no page can
   forget one:
     pressed  disabled at once; its row says "Pausing… 12s · step";
     blocking every control on the same scope is disabled while anything
              holds it — this tab's request or another operator's, from
              /api/actions — with a tooltip naming what holds it;
     done     the verdict beside the controls (✓ / refused — why).
   Confirmations are built in (actFire's ask), so a dialog is one declaration,
   checkbox included (#898's force stop, unhire's logout). */
var ACT_ING={"power-off":"Stopping","force-stop":"Stopping","power-on":"Starting","pause":"Pausing",
  "resume":"Resuming","restart":"Restarting","unhire":"Unhiring","logout":"Removing the login",
  "pool-assign":"Assigning","pool-unassign":"Clearing","credentials-set":"Setting",
  "start-all":"Starting all","stop-all":"Stopping all","wake-silent":"Waking","message":"Sending"};
function actHeld(el){return inflightOf(el.dataset.scope||"fleet");}
function actMine(el,held){
  if(!held)return false;
  if(held.action===el.dataset.act)return true;
  return (el.dataset.actAlso||"").split(" ").indexOf(held.action)>=0;
}
/* The row a control's verdict and progress are said in: its bar, its form's
   actions, or its table cell. */
function actSlot(el){
  var row=el.closest(".pgbar,.regacts,.actrow,td")||el.parentNode;
  var v=null;
  for(var i=0;i<row.children.length;i++)if(row.children[i].classList.contains("pgverdict")){v=row.children[i];break;}
  if(!v){v=document.createElement("div");v.className="pgverdict";v.setAttribute("role","status");row.appendChild(v);}
  return v;
}
function actControls(){
  if(!LIVE)return;
  var now=Date.now()/1000,said={};
  [].forEach.call(document.querySelectorAll("[data-act]"),function(el){
    var held=actHeld(el),mine=actMine(el,held);
    setBusy(el,!!held,mine);
    var secs=held&&held.since?Math.max(0,Math.round(now-held.since)):0;
    el.title=held?("busy: "+busyWhat(held)+", "+secs+"s — wait for it to finish"):(el.dataset.tip||"");
    if(mine){
      var slot=actSlot(el);said[slot.dataset.k=slot.dataset.k||String(Math.random())]=1;
      var srv=(el.dataset.scope||"").indexOf("box:")===0?(INFL.server.boxes||{})[el.dataset.scope.slice(4)]:null;
      var step=(srv&&srv.step)||held.step||"";
      slot.classList.remove("bad","good");slot.classList.add("work");
      slot.textContent="⟳ "+(ACT_ING[held.action]||held.action)+"… "+secs+"s"+(step&&step!==held.action?" · "+step:"");
    }
  });
  /* A row whose action finished, and that this tab did not answer (another
     operator's), stops saying it is working. */
  [].forEach.call(document.querySelectorAll(".pgverdict.work"),function(v){
    if(!said[v.dataset.k]){v.classList.remove("work");if(/^⟳/.test(v.textContent))v.textContent="";}
  });
}
/* The verdict of one action, beside its controls: the CLI's own sentence. */
function actVerdict(slot,r,okText){
  if(!slot)return;
  slot.classList.remove("work");
  var ok=!!(r&&r.ok),row=(r&&r.results||[])[0]||{};
  var said=String(row.out||"").split("\n").filter(Boolean).pop()||"";
  slot.textContent=ok?("✓ "+(okText||said||"done")):("✗ refused — "+(said||replyWhy(r)));
  slot.classList.toggle("bad",!ok);slot.classList.toggle("good",ok);
  if(!ok)setStatus(slot.textContent,true);
}
/* A confirmation with an optional checkbox: {title, text, check, danger} ->
   Promise<{ok, checked}>. One dialog for every action that asks. */
function askConfirm(o){
  return new Promise(function(done){
    var bg=document.createElement("div");bg.className="askbg";
    bg.innerHTML='<div class="askbox" role="dialog" aria-modal="true" aria-labelledby="asktitle">'
      +'<div class="asktitle" id="asktitle">'+esc(o.title)+'</div>'
      +'<div class="asktext">'+esc(o.text).replace(/\n/g,"<br>")+'</div>'
      +(o.check?'<label class="askcheck"><input type="checkbox" data-k="ask-check"> <span>'+esc(o.check)+'</span></label>'
        +(o.checkText?'<div class="asktext asksub" data-k="ask-sub" hidden>'+esc(o.checkText)+'</div>':''):'')
      +'<div class="regacts"><button class="lbtn'+(o.danger?' rosdrop':'')+'" data-k="ask-ok">'+esc(o.ok||"Confirm")+'</button>'
      +'<button class="lbtn" data-k="ask-cancel">Cancel</button></div></div>';
    document.body.appendChild(bg);
    var box=bg.querySelector('[data-k="ask-check"]'),sub=bg.querySelector('[data-k="ask-sub"]');
    if(box&&sub)box.addEventListener("change",function(){sub.hidden=!box.checked;});
    var close=function(ok){document.removeEventListener("keydown",key,true);bg.remove();done({ok:ok,checked:!!(box&&box.checked)});};
    var key=function(e){if(e.key==="Escape"){e.stopPropagation();close(false);}};
    document.addEventListener("keydown",key,true);
    bg.addEventListener("click",function(e){
      if(e.target===bg||e.target.closest('[data-k="ask-cancel"]'))close(false);
      else if(e.target.closest('[data-k="ask-ok"]'))close(true);
    });
    var okb=bg.querySelector('[data-k="ask-ok"]');if(okb)okb.focus();
  });
}
/* What each member action asks first, given the member's unit (#898). */
var ACT_ASK={
  "power-off":function(b){return {title:"Stop "+b+"?",ok:"Stop",
    text:b+" finishes the run it is in, then its box is drained and stopped. It keeps its claims, and the host tick will not start it until you press Start.",
    check:"Force stop: end the session now",checkText:"The run in progress is killed. The next Start resumes the interrupted work."};},
  "unhire":function(b){return {title:"Unhire "+b+"?",ok:"Unhire",danger:true,
    text:"Its claims go back to the board for another member to take (an issue whose work is already its pull request is kept and named). Its cron is disarmed, and its box is stopped and kept. Hire puts it back on duty.",
    check:"Also remove its logins from the box",checkText:"gh, its agent and Telegram are removed; after a Hire it cannot work until they are set again."};},
  "pause":function(b){return null;},
  "logout":function(b,x){return {title:"Remove "+b+"'s "+x.service+" login?",ok:"Remove",danger:true,
    text:"The login is deleted from its box and its pool entry is unassigned. "+(x.service==="tg"?b+" sends no alerts until a bot is set again.":b+" cannot work on its board until a "+x.service+" login is set again, and the host tick does not wake it meanwhile.")};}
};
/* Fire EL's action on its scope: ask, hold, answer beside it. */
function actFire(el,extra){
  if(!LIVE)return Promise.resolve(null);
  var scope=el.dataset.scope||"fleet",action=el.dataset.act,box=scope.indexOf("box:")===0?scope.slice(4):"";
  var u=box?unitOf(box):null;
  if(action==="pause"&&u&&(u.intent==="paused"||u.paused))action="resume";
  var held=inflightOf(scope);
  if(held){actVerdict(actSlot(el),{ok:false,error:"busy: "+busyWhat(held)+" — wait for it to finish"});return Promise.resolve(null);}
  var ask=ACT_ASK[action]?ACT_ASK[action](box,extra||{}):null;
  return (ask?askConfirm(ask):Promise.resolve({ok:true,checked:false})).then(function(c){
    if(!c.ok)return null;
    var body=Object.assign({box:box},extra||{});
    if(action==="power-off"&&c.checked)body.force=true;
    if(action==="unhire"&&c.checked)body.logout=true;
    var slot=actSlot(el);
    slot.classList.remove("bad","good");slot.classList.add("work");slot.textContent="⟳ "+(ACT_ING[action]||action)+"…";
    return act(scope,action,body).then(function(r){
      actVerdict(slot,r);
      return r;
    });
  });
}
function applyBusy(){
  if(!LIVE)return;
  var fb=inflightOf("fleet");
  ["g-start","g-stop","g-wake"].forEach(function(id){setBusy(document.getElementById(id),!!fb,!!fb&&ACT_BTN[fb.action]===id);});
  /* The console of the box on screen: every control that changes it. */
  var bb=BOX?boxBusy(BOX):null,a=bb&&bb.action;
  setBusy(document.getElementById("a-pause"),!!bb,a==="pause"||a==="resume");
  setBusy(document.getElementById("a-restart"),!!bb,a==="restart");
  setBusy(document.getElementById("c-send"),!!bb,a==="message");
  composerState();
  setBusy(document.getElementById("ac-restart"),!!bb,a==="restart");
  setBusy(document.getElementById("ac-force"),!!bb,a==="force-stop");
  [].forEach.call(document.querySelectorAll("#w-queue .pw"),function(b){
    setBusy(b,!!bb,(a==="power-on"&&b.dataset.pw==="on")||(a==="power-off"&&b.dataset.pw==="off"));
  });
  /* The overlays: each credentials row by its box, the two editors by theirs. */
  [].forEach.call(document.querySelectorAll("#credlist tr.credrow"),function(tr){
    var e=boxBusy(tr.dataset.box);
    setBusy(tr.querySelector('[data-cred="set"]'),!!e,!!e&&e.action==="credentials-set");
  });
  var rs=inflightOf("ov:roster");
  [].forEach.call(document.querySelectorAll('#rosbody [data-ros]'),function(b){setBusy(b,!!rs,!!rs&&b.dataset.ros==="save");});
  var rg=inflightOf("ov:reg");
  [].forEach.call(document.querySelectorAll('#regbody [data-reg]'),function(b){setBusy(b,!!rg,!!rg&&b.dataset.spin==="1");});
  /* The fleet action's progress: boxes done of boxes asked, indeterminate
     until the collector has counted them. */
  var pg=document.getElementById("actprog");
  if(pg){
    pg.classList.toggle("on",!!fb);
    var tot=fb&&fb.total,done=fb&&fb.done;
    pg.classList.toggle("indet",!!fb&&!tot);
    pg.firstChild.style.width=(fb&&tot)?Math.round(100*done/tot)+"%":"";
    pg.title=fb?(fb.action+(tot?" · "+done+"/"+tot+" boxes":"")):"";
  }
  actControls();
  busyStatus();
}
/* While THIS tab waits, the status line says what it is waiting for, with the
   step the collector reports and the seconds so far — never a bare "…" that
   reads the same at second one and minute three. */
function busyStatus(){
  var keys=Object.keys(INFL.local);if(!keys.length)return;
  if(INFL.hold&&Date.now()<INFL.hold)return;
  var now=Date.now()/1000,k=keys[keys.length-1],l=INFL.local[k];
  var srv=k==="fleet"?INFL.server.fleet:(l.box?(INFL.server.boxes||{})[l.box]:null);
  var step=(srv&&srv.step)||"",prog=(k==="fleet"&&srv&&srv.total)?" · "+srv.done+"/"+srv.total+" boxes":"";
  setStatus("⟳ "+l.action+(l.box?" "+l.box:"")+(step?" · "+step:"")+prog+" · "+Math.max(0,Math.round(now-l.since))+"s…",false);
}
function pollActions(){
  if(!LIVE)return;
  INFL.last=Date.now();
  api("/api/actions").then(function(r){if(r&&r.boxes){INFL.server=r;applyBusy();}}).catch(function(){});
}
/* Every second while anything is in flight anywhere, every few seconds
   otherwise — so an action another operator started shows up here as fast as
   it would on their screen. */
setInterval(function(){
  if(!LIVE)return;
  var hot=Object.keys(INFL.local).length||INFL.server.fleet||Object.keys(INFL.server.boxes||{}).length;
  if(hot||Date.now()-INFL.last>5000)pollActions();
  if(hot)applyBusy();
},1000);
function esc(s){return String(s).replace(/[&<>"']/g,function(c){return c==="&"?"&amp;":c==="<"?"&lt;":c===">"?"&gt;":c==='"'?"&quot;":"&#39;";});}
function stampVersion(s){var m=String(s||"").match(/^crew@([0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9][A-Za-z0-9.-]*)?)(?:\s|$)/);return m?m[1]:"unknown";}
function clockStr(){var d=new Date();return pad2(d.getUTCHours())+":"+pad2(d.getUTCMinutes())+":"+pad2(d.getUTCSeconds());}
/* The floor with nothing on it. #204 made an empty grid a state an operator
   reaches on purpose — a roster written before the first `crew hire` draws no
   console at all — and a blank stage with no words on it is the "fresh
   operator sees a blank page and no next step" the issue names as a
   requirement on the fix, not a side effect of it.

   DOM, not canvas: the grid is painted every frame and this is not, so it
   belongs with the rest of the chrome the fleetbar owns — and a rendered-page
   assertion can read it, which is the regression shape #203 recorded, where
   every collector assertion stayed green while the page said the wrong thing.

   It says the two things the count alone cannot: how many boxes are declared,
   and the command that turns one of them into a console. */
function syncEmptyFloor(){
  var el=document.getElementById("emptyfloor");if(!el)return;
  var show=LIVE&&VIEW==="floor"&&!ROSTER.length;
  el.classList.toggle("on",show);
  if(!show){el.innerHTML="";return;}
  el.innerHTML=DECLARED
    ? '<div class="eh">NO BOX IS HIRED YET</div>'
      +'<div class="eb">The fleet roster declares <b>'+DECLARED+'</b> box'
      +(DECLARED===1?'':'es')+', and none of them is running an engine. '
      +'A console appears here as its box is hired.</div>'
      +'<div class="ec">crew hire &lt;box&gt;</div>'
    : '<div class="eh">THE FLEET ROSTER IS EMPTY</div>'
      +'<div class="eb">No box is declared, so there is nothing to hire yet. '
      +'Add boxes to the fleet roster, then create and hire them.</div>'
      +'<div class="ec">crew new &lt;box&gt;</div>';
}
function buildTiles(){var ct=fleetCounts(),q=0;ROSTER.forEach(function(u){q+=dataOf(UNITID(u),u.room).queue.length;});
  function tl(n,l,c,al,ti){return '<div class="tile'+(al?' alert':'')+'"'+(ti?' title="'+esc(ti)+'"':'')+'><span class="n" style="color:'+c+'">'+n+'</span><span class="l">'+l+'</span></div>';}
  /* `disarmed` sits between idle and silent because that is where it belongs
     on the operator's ladder: nothing is wrong, nothing is running. It is
     never given the alert class — the pulsing red border is the fleet's one
     "look at this now" mark, and a fleet the operator disarmed on purpose must
     not be able to trigger it (#189, #203). Five tiles became six rather than
     six meanings sharing five tiles. */
  /* `units` counts what the fleet DECLARES, which is what /api/fleet carries
     and what `crew status` lists — unchanged by #204's grid filter, so the two
     readers still agree about how big the fleet is. In DEMO there is no
     collector and no declared count, so the placeholder roster is its own
     answer. */
  var declared=LIVE?DECLARED:ROSTER.length;
  /* ...and `hired` says how many of them got a console, ONLY when that is a
     different number. A permanent "26 hired" beside "26 units" is furniture on
     every healthy fleet — the same rule DISARMED and ALERT already follow —
     while a fleet with boxes missing from the grid must never look like a
     fleet that is simply smaller. This tile is the "visible count rather than
     a silent omission" the issue asks for. */
  var hidden=declared-ROSTER.length;
  var hire=hidden>0?tl(ROSTER.length,"hired","#8aa0b8",false,
    hidden+(hidden===1?" declared box has":" declared boxes have")
    +" no console: not hired — crew hire <box>"):"";
  var limited=ct.limited?tl(ct.limited,"limited","#ff5147",true):"";
  var el=document.getElementById("tiles");if(el)el.innerHTML=tl(declared,"units","#c7d4e4")+hire+tl(ct.working,"working","#f7bd4e")+tl(ct.idle,"idle","#5fce9b")+(ct.asleep?tl(ct.asleep,"asleep","#7f97b0"):"")+(ct.held?tl(ct.held,"held","#f7bd4e"):"")+tl(ct.suppressed,"suppressed","#f28b54",ct.suppressed>0)+limited+tl(ct.disarmed,"disarmed","#8aa0b8")+tl(ct.silent,"silent","#ff5147",ct.silent>0)+tl(q,"queued","#5fd6ff");paintCallHUD();}
function populateDash(){
  if(VIEW!=="room")return;
  /* The art-preview toggles can set any STATE; live data may disagree. Only
     claim a session is running when there is one to count. */
  var d=dataOf(BOX,ROOM),id=UNIT(),vc=ROLECOL(unitOf(BOX)||{room:ROOM}),off=STATE==="offline",suppressed=STATE==="suppressed",limited=LIVE&&STATE==="idle"&&!(d.authfail&&d.authfail.length)&&!!d.limited,work=STATE==="working"&&!!(d.cur||!LIVE);
  /* PAUSED, DISARMED or "" — the one thing standing between this console and
     the word SILENT. Every readout below that used to key off `off` alone now
     asks this first; `off` still decides the shape of the panel, this decides
     what it is allowed to shout (#203). */
  var stw=off?stoppedWord(d):"";
  /* ASLEEP (#875): the host tick's own stop, said calm — never SILENT. */
  var heldS=STATE==="held",asleep=STATE==="asleep"||heldS;
  var sc=heldS?"#f7bd4e":asleep?"#7f97b0":stw?"#8aa0b8":off?"#ff5147":suppressed?"#f28b54":limited?"#ff5147":work?"#f7bd4e":"#5fce9b",sl=heldS?heldWord(unitOf(BOX)):asleep?"ASLEEP":stw||(off?"SILENT":suppressed?"SUPPRESSED":limited?"LIMITED":work?(d.kind==="build"?"BUILDING":d.kind==="review"?"REVIEWING":"DISPATCHING"):"STANDBY");
  document.getElementById("w-id").innerHTML='<div class="idc"><div class="av" style="background:'+hexA(vc,0.16)+';box-shadow:inset 0 0 0 1px '+hexA(vc,0.5)+';color:'+vc+'" title="'+esc(roleOf(unitOf(BOX)||{room:ROOM})||"no single role")+'">'+ROLEGLYPH(unitOf(BOX)||{room:ROOM})+'</div><div><div class="nm">'+id+'</div><div class="rl">'+AGENT+' · '+ROOM+'</div><span class="pill" style="color:'+sc+';background:'+hexA(sc,0.14)+';box-shadow:inset 0 0 0 1px '+hexA(sc,0.4)+'">● '+sl+'</span></div></div><div class="spark" title="24h activity">'+(off?"":d.spark.map(function(v,i){return '<span style="height:'+Math.round(v*100)+'%;background:'+hexA(vc,i>=d.spark.length-4?0.95:0.42)+'"></span>';}).join(''))+'</div>';
  /* In LIVE mode every value here is what the box reported this poll; the
     DEMO strings it replaces were the placeholders #38 was filed about. */
  var vBox=off?"unreachable":"gh ✓ · box ✓", vCron=off?"SILENT":"≤2m ago", vRc=(off||!d.sessions.length)?"—":d.sessions[0].rc;
  if(LIVE){
    vBox=credGlyph("gh",d.gh)+" · "+credGlyph(AGENT,d.vendor);
    /* Was `d.paused?"PAUSED":…`, which is why paused was the one state already
       half-right here and disarmed was not started: this vital named the
       operator's pause and then fell through to SILENT for a box with no cron
       line at all. */
    vCron=heldS?heldWord(unitOf(BOX))+" · by operator":asleep?"ASLEEP · wakes on work":stw||((d.cron.age===null||d.cron.age===undefined)?"no ticks yet":(d.cron.ok?fmtDur(d.cron.age)+" ago":"SILENT · "+fmtDur(d.cron.age)));
    if(d.note&&!d.engine)vBox=esc(d.note);
  }
  document.getElementById("w-vitals").innerHTML='<div class="wt"><span class="dot"></span>VITALS</div><div class="kv">'
    +'<span class="k">Box</span><span class="v" style="color:'+(off?"#ff5147":credColour(d))+'">'+vBox+'</span>'
    /* Directly under Box, because it answers the same question on a much
       shorter clock: Box is what the last evidence poll concluded up to a
       minute ago, Heartbeat is whether the guest answered seconds ago. */
    +'<span class="k">Heartbeat</span><span class="v" id="v-ping" style="color:'+pingColour(d)+'">'+pingText(d)+'</span>'
    +'<span class="k">Engine</span><span class="v">'+(d.engine?esc(stampVersion(d.engine))+integrityMark(d.integrity):"—")+'</span>'
    +'<span class="k">Uptime</span><span class="v">'+(off&&!LIVE?"—":(d.up.h+"h "+pad2(d.up.m)+"m"))+'</span>'
    +'<span class="k">Cron</span><span class="v" style="color:'+(stw?"#8aa0b8":off?"#ff5147":"#c7d4e4")+'">'+vCron+'</span>'
    +'<span class="k">Repo</span><span class="v">'+esc(d.repo||"—")+'</span>'
    +'<span class="k">Sessions today</span><span class="v">'+d.today+'</span>'
    +'<span class="k">Last rc</span><span class="v">'+vRc+'</span>'
    /* #483 — the box's own vitals, below the fleet-shaped rows above it.
       Omitted entirely on a box whose engine predates the probe: this widget
       has always drawn what is KNOWN, and six em-dashes claiming to be a
       hardware reading is the one thing worse than not drawing them. */
    /* #488 — what this box actually watches, and whether that is the whole
       fleet-wide list or a selection from it. Empty until /api/registries has
       answered, and in DEMO mode forever: a placeholder count here would be
       the invented telemetry #38 was filed about. */
    +boxVitalsRows(d.vitals).concat(tickHealthRows(d.tickHealth)).concat(registryRow(BOX)).map(function(r){
      return '<span class="k">'+esc(r[0])+'</span><span class="v"'
        +(r[0]==="Finding"||(r[0]==="Registry"&&/SELECTED/.test(r[1]))?' style="color:#f7bd4e"':'')+'>'+esc(r[1])+'</span>';
    }).join('')+'</div>';
  document.getElementById("w-queue").innerHTML='<div class="wt"><span class="dot"></span>WORK QUEUE · q'+d.queue.length+'</div><div class="qchips">'
    /* Live keys are whatever the duty modules logged — an issue number, but
       also "ready 2", "resume", "3 mention". Only number them when they are
       numbers. */
    +(d.queue.length?d.queue.map(queueChip).join(''):'<span style="color:#46566a;font-family:var(--mono);font-size:10px">— empty —</span>')+'</div>'
    +'<div class="wt" style="margin-top:16px"><span class="dot"></span>ACCESS</div><div class="access">'
    +ab("ac-repo","⎇ &nbsp;Open repo · "+esc(d.repo||"—"))+ab("ac-term","◱ &nbsp;Copy box shell command")
    +ab("ac-logs","▤ &nbsp;Raw session logs")+ab("ac-restart","↻ &nbsp;Restart box")
    /* #488 — the per-box override, reached from this box's own console and
       sitting with every other per-box control rather than in the fleet
       chrome. It edits a host file; nothing here reaches into the guest, so
       unlike its neighbours it stays lit on an unreachable box. */
    +ab("ac-reg","☰ &nbsp;Member page · logins, scope")
    +'<div style="display:flex;gap:6px"><button class="lbtn pw'+(LIVE?'':' woff')+'" data-pw="off"'+(LIVE?'':' title="'+CTL_TIP+'"')+' style="flex:1;text-align:center;'+(off?'opacity:.5':'color:#ff8a7c;border-color:#3a1c1c')+'">⏻ Power off</button><button class="lbtn pw'+(LIVE?'':' woff')+'" data-pw="on"'+(LIVE?'':' title="'+CTL_TIP+'"')+' style="flex:1;text-align:center;'+(off?'color:#5fce9b;border-color:#1c3a2a':'opacity:.5')+'">⭘ Power on</button></div>'
    /* #486 D4 — a DISTINCT control that names its own violence, on its own
       line below the graceful pair rather than inside their row: an operator
       reaching for Power off must not be one mis-click from a kill. The label
       says what it DOES, not what it is called, and it is the only red-on-red
       button on the panel.

       Dimmed on a box somebody STOPPED, lit on one that stopped ANSWERING.
       The two are the same `state:"offline"` on the wire — the collector
       serves a wedged box offline on purpose — so dimming on `off` alone
       would grey out precisely the box this control exists for. The wedge
       carve-out is what makes the dim safe. */
    +'<button class="lbtn'+(LIVE?'':' woff')+'" id="ac-force"'+(LIVE?'':' title="'+CTL_TIP+'"')+' style="text-align:center;color:#ff5147;border-color:#3a1c1c'+(off&&!unreachableBox(d)?';opacity:.5':'')+'">&#10006; &nbsp;Force stop &middot; kills the guest</button></div>';
  var cs='<div class="wt"><span class="dot"></span>CURRENT SESSION</div><div class="cursess">';
  /* The note under the big card always named the real reason, so an operator
     who read the sub-text was never blind — but the word in 40px type above it
     said SILENT for all three, and that is the one the eye takes. */
  if(off)cs+='<div class="big" style="color:'+(stw?"#8aa0b8":"#ff5147")+'">— '+(stw||"SILENT")+' —</div><div class="task">'+esc(LIVE&&d.note?d.note:"no active session · cron missed")+'</div>'+(d.source==="stored"?'<div class="task" id="cur-stored" style="color:#8aa0b8">off · stored '+storedClock(d.storedAt)+'</div>':'');
  /* STUCK outranks the running-session view even though a session IS running.
     That is the whole point: cron is ticking, duty.log is fresh, the box looks
     busy — and it has been holding the same lock for longer than two tick
     boundaries. Showing the elapsed timer alone reads as healthy progress.
     No progress bar here either; there is no progress to draw. */
  else if(LIVE&&d.lock&&d.lock.stuck)cs+='<div class="big" id="cur-el" style="color:#ff5147">'+fmtDur(d.lock.held)+'</div><div class="task" id="cur-stuck" style="color:#ff8a7c">'+stuckLine(d)+'</div>';
  else if(suppressed)cs+='<div class="big" style="color:#f28b54">SUPPRESSED</div><div class="task">'+esc(d.note||"zero-action resume breaker")+'</div>';
  else if(limited)cs+='<div class="big" style="color:#ff5147">LIMITED</div><div class="task">'+esc(d.note||"operating limit")+'</div>';
  else if(work)cs+='<div class="big" id="cur-el">'+fmtDur(Math.floor(Date.now()/1000)-d.cur.start)+'</div><div class="task">'+esc(d.kind)+' · '+esc(d.cur.key)+'</div><div class="pbar"><i></i></div>';
  /* ASLEEP (#875): stopped, and the host tick starts it on work — said calm,
     with the collector's note, never STANDBY (it is not running) nor SILENT. */
  else if(STATE==="held")cs+='<div class="big" style="color:#f7bd4e">'+esc(heldWord(unitOf(BOX)))+'</div><div class="task">'+esc(LIVE&&d.note?d.note:"held by the operator")+'</div>';
  else if(STATE==="asleep")cs+='<div class="big" style="color:#7f97b0">ASLEEP</div><div class="task">'+esc(LIVE&&d.note?d.note:"the host tick wakes it when its board has work")+'</div>';
  else cs+='<div class="big" style="color:#5fce9b">STANDBY</div><div class="task">idle · awaiting next tick</div>';
  document.getElementById("w-current").innerHTML=cs+'</div>';
  var mk=d.kind==="build"?"Build":d.kind==="review"?"Review":"Triage";
  document.getElementById("w-metrics").innerHTML='<div class="wt"><span class="dot"></span>TIME METRICS</div><div class="mgrid">'
    +'<div class="mcell"><div class="mv">'+fmtDur(d.longest)+'</div><div class="ml">Longest '+mk+'</div></div>'
    +'<div class="mcell"><div class="mv">'+fmtDur(d.avg)+'</div><div class="ml">Avg session</div></div>'
    +'<div class="mcell"><div class="mv">'+d.today+'</div><div class="ml">Runs today</div></div>'
    +'<div class="mcell"><div class="mv" style="color:'+(d.success>85?"#5fce9b":"#f7bd4e")+'">'+d.success+'%</div><div class="ml">Success rc0</div></div></div>';
  var sh='<div class="wt"><span class="dot"></span>SESSION HISTORY</div>'+logsSummary(d.sessions||[])+'<div class="feed" id="dfeed">';
  d.sessions.forEach(function(s,i){var label=(s.acted==="no"?"no-op":s.out)+(s.reply?" — "+s.reply:"");var cls=sessionClass(s),why=s.log_unavailable==="start-aged-out"?"start aged out":s.log_unavailable==="log-reaped"?"log reaped":"log unavailable";sh+='<div class="fev k-'+s.kind+(s.log?' session-log':' session-log-off')+'"'+(s.log?' role="button" tabindex="0" data-session="'+i+'" title="View transcript · last 500 lines"':' title="Transcript unavailable · '+why+'"')+'><span class="ago">'+s.ago+'m</span><span class="kd">'+s.kind+'</span><span class="'+cls+'" style="flex:1;overflow:hidden;text-overflow:ellipsis">'+esc(label)+'</span>'+(s.peak?'<span style="color:#46566a">'+fmtKiB(s.peak)+'</span>':'')+'<span style="color:#46566a">'+fmtDur(s.dur)+'</span><span class="transcript">'+(s.log?'▤ transcript':'— '+why)+'</span></div>';});
  sh+='</div>';
  var floorEvents=d.floorEvents||[],limitDropped=d.limitDropped||0;
  if(floorEvents.length||limitDropped){
    sh+='<div class="limitfeed"><div>OPERATING LIMIT EVENTS</div>';
    floorEvents.forEach(function(e){sh+='<div class="lev"><span class="sev-'+(e.severity==="error"?"error":"warn")+'">'+esc(e.severity.toUpperCase())+'</span><span>'+esc(e.name)+' '+e.measured+'/'+e.limit+' · '+esc(e.subject)+' · '+esc(e.cause)+'</span></div>';});
    if(limitDropped)sh+='<div class="drop">'+limitDropped+' older event'+(limitDropped===1?'':'s')+' dropped by retention</div>';
    sh+='</div>';
  }
  document.getElementById("w-sessions").innerHTML=sh;
  document.getElementById("dfeed").addEventListener("click",function(e){var row=e.target.closest("[data-session]");if(row){var s=d.sessions[Number(row.dataset.session)];if(s&&s.log)openLogs(BOX,s.log,s);}});
  document.getElementById("dfeed").addEventListener("keydown",function(e){if(e.key!=="Enter"&&e.key!==" ")return;var row=e.target.closest("[data-session]");if(row){e.preventDefault();row.click();}});
  document.getElementById("c-target").textContent="▸ MESSAGE "+id;
  var ci=document.getElementById("c-in");if(ci)ci.placeholder="Send a prompt to "+id+"…";
  /* Follows d.paused, not the working state: an idle but unpaused box was
     offering "Resume" while its click correctly sent `pause`. */
  var ap=document.getElementById("a-pause"),resumeIt=(LIVE&&d.paused)||(!LIVE&&!work);
  ap.querySelector(".lb").textContent=resumeIt?"Resume":"Pause";ap.querySelector(".ic").textContent=resumeIt?"▶":"❚❚";
  paintCellHUD();
  /* The rail was just repainted: its controls take the in-flight state again. */
  applyBusy();
}
function updateCurrent(){if(VIEW!=="room"||STATE!=="working")return;var d=dataOf(BOX,ROOM);var el=document.getElementById("cur-el");if(!el)return;
  /* A stuck box is still STATE==="working" and may still have a d.cur, so
     without this branch the per-second tick overwrote the red held-duration
     with the session's own elapsed time — quietly restoring the healthy-
     looking readout the STUCK panel exists to replace. Keep counting, but
     count the thing that is wrong. */
  if(LIVE&&d.lock&&d.lock.stuck){el.textContent=fmtDur(d.lock.held+Math.floor((Date.now()-LASTPOLL)/1000));return;}
  if(!d.cur)return;el.textContent=fmtDur(Math.floor(Date.now()/1000)-d.cur.start);}
/* The STUCK panel's sub-line, and it NAMES THE BOUND (#610). An age alone
   cannot tell an operator a wedge from a threshold somebody raised: "held 62m"
   is alarming until you know the lane was entitled to 60, and it is nothing at
   all until you know it was entitled to 10. The bound came from the collector
   with the verdict — `units.stuck_verdict` decided both — so the page spells no
   threshold of its own here, the rule this file already follows for
   `ping.wedged`.

   Three shapes, matching the three the collector's own note has, because the
   note and the panel are read by the same operator about the same box:
     · a ceiling was declared — name the lane and its ceiling
     · nothing in flight — say so, and name STUCK_AFTER_S
     · in flight, ceiling unknown (a box older than the `timeout=` token) —
       today's sentence unchanged, because there is no bound to name that the
       box has told us about. */
function stuckLine(d){
  var head='STUCK · lock held '+fmtDur(d.lock.held);
  var tail=d.cur?' · '+esc(d.kind)+' '+esc(d.cur.key):'';
  if(d.lock.ceiling)return head+' · past the '+esc(d.cur?d.cur.kind:"session")+' ceiling of '+fmtDur(d.lock.ceiling)+tail;
  if(!d.cur&&d.lock.bound)return head+' · no session in flight, past '+fmtDur(d.lock.bound);
  return head+tail;
}
function mrow(k,v){return '<div class="mrow"><span class="mk">'+k+'</span><span class="mvv">'+v+'</span></div>';}
/* --- credential + heartbeat rendering -----------------------------------
   THREE credential states, not two. The probe stopped answering `ok` when it
   stopped testing credentials: it now reports what the duty engine last
   observed, and "no failure has been reported" is not the same claim as "I
   just checked and it works". Collapsing them back into a tick/cross here
   would put the lie straight back on screen — and rendering anything that is
   not the string "ok" as a cross (which this did) marked every healthy box
   as logged out the moment the vocabulary changed. */
function credGlyph(label,v){
  if(v==="flowing")return label+" ✓";
  if(v==="missing")return label+" ✗";
  /* stale: the engine is installed but not ticking, so nothing has been able
     to find out. Distinct from unknown (never installed) and emphatically
     distinct from ✓ — a disarmed box with a dead token used to render a tick
     here, which is the single most misleading thing this panel could say. */
  if(v==="stale")return label+" ~";
  /* waiting: hired, armed, and no tick has happened YET — distinct from stale,
     which claims we used to hear from this box. The operator's action differs:
     stale is "go find out why it stopped", waiting is "wait one tick boundary".
     Rendering them alike told a minute-old hire it had gone silent (#265). */
  if(v==="waiting")return label+" …";
  return label+" ?";               /* unknown: no engine has run, so nothing is known */
}
/* The engine's INTEGRITY, rendered beside the version it claims (#159, #190).
   The version alone is what install.sh wrote once; this is what the files on
   the box hash to NOW, so a hand-edited engine says so here instead of showing
   its shipped stamp forever. "Is my fleet running what I think it is?" was made
   answerable by #159 and the answer never reached the operator looking at this
   page.
   The VERDICT, never the build provenance. stampVersion() strips `crew@` and
   the commit on purpose and the walk asserts they stay stripped; rendering the
   stamp here would red that check and tell the operator nothing about whether
   the tree still matches it.
   The words are `crew status`'s INTEGRITY column verbatim, not synonyms: a CLI
   and a floor holding private vocabularies for one fact is what #38 was filed
   about, and MODIFIED shouts here for the reason it shouts there — it is the
   one value an operator must not skim past.
   "" is a box that did not answer (a probe that could not run), and renders
   nothing: an unhired box has no engine line at all, and an engine too old to
   carry the tool still answers `unverified`. */
function integrityMark(v){
  if(v==="current")return '<span class="ig" style="color:#5fce9b" title="every engine file is what the recorded install shipped">✓ current</span>';
  if(v==="modified")return '<span class="ig" style="color:#ff5147" title="the engine files diverge from the recorded install — crew status names them">⚠ MODIFIED</span>';
  if(v==="unverified")return '<span class="ig" style="color:#f7bd4e" title="no readable manifest: hired before content stamping, or by another format — the next crew upgrade records one">~ unverified</span>';
  return "";
}
function credColour(d){
  if(d.gh==="missing"||d.vendor==="missing")return "#ff5147";
  if(d.gh==="flowing"&&d.vendor==="flowing")return "#5fce9b";
  /* stale, waiting or unknown: not established, not green. `waiting` shares the
     amber deliberately — a box we have not heard from yet has not proved its
     credentials work, and green is a claim only a completed tick can support. */
  return "#f7bd4e";
}
/* The ping tier. `null` means this collector never reported one — an older
   floor.py, or a box it skipped because it is stopped — and must read as "—",
   never as a failure. */
function pingText(d){
  if(!LIVE)return "—";
  if(!d.ping)return "—";
  /* Stale outranks ok: the tier has not run recently enough for its last
     answer to be a claim about now, and showing "8ms · ok" from an arbitrarily
     old round is stale green on a liveness widget — the exact thing this tier
     was added to prevent. */
  if(d.ping.stale)return "stale · "+fmtDur(d.ping.age)+" old";
  if(d.ping.ok)return d.ping.ms+"ms · "+d.ping.age+"s ago";
  return "no answer · "+d.ping.fails+" missed";
}
function pingColour(d){
  if(!LIVE||!d.ping)return "#46566a";
  if(d.ping.stale)return "#f7bd4e";   /* amber: unknown, not green and not red */
  return d.ping.ok?"#5fce9b":"#ff5147";
}
/* Access-panel button: live ones are real, demo ones keep the .woff tooltip
   that says why they do nothing. */
function ab(id,label){return '<button class="lbtn'+(LIVE?'':' woff')+'" id="'+id+'"'+(LIVE?'':' title="'+CTL_TIP+'"')+'>'+label+'</button>';}
/* unreachableBox DATA — has this box stopped answering, for the WORDS on a
   control (#486). The collector decides what actually happens: floor/fleet.py's
   wedged() is the rule, restart asks it there, and `ping.wedged` is that same
   answer served. So this is not the page's opinion of the same evidence — it
   is the collector's verdict, which is the only way the confirm an operator
   reads can be a promise about the path the host will take.

   Re-deriving it here from the miss count and a constant of our own was the
   first shape and it was wrong: a page-side 3 against a configurable
   `CREW_FLOOR_PING_FAILS` meant that at a threshold of 2 — what this repo's
   own suite runs — the collector force-stopped a guest the dialog described
   as a graceful restart. Staleness is folded into wedged() for the same
   reason it belongs there: a tier that has not run recently is unmeasured,
   and "about to be killed" is the one direction this sentence must not be
   wrong in. One rule, one place, one answer on the wire. */
function unreachableBox(d){return !!(LIVE&&d&&d.ping&&d.ping.wedged);}
/* restartPlan — the confirm text for Restart, which is one control with two
   paths, AND the mode that text promised, from ONE evaluation of the verdict.

   Naming only the gentle path would be the "graceful stop that silently became
   a force stop" #486 D1 refuses, moved from the code into the sentence. But
   the sentence alone cannot keep that promise: this fleet snapshot is up to
   one poll old (POLL_MS), and the collector re-reads the ping map when the
   POST lands. A box crossing the wedge boundary in that window let an operator
   confirm the gentle sentence over a host that then ran `stop --force` — one
   rule, still, but evaluated at two times, which is two answers.

   So `mode` rides along on the request as the operator's AUTHORISATION: not an
   instruction to the collector, which still decides for itself, but a record
   of which sentence was on screen. The collector compares the two and refuses
   if they disagree, having fired nothing. Both fields come out of one `u`
   here for the reason the whole round exists — read the verdict twice and the
   words and the mode could themselves drift apart. */
function restartPlan(box,d){var u=unreachableBox(d);return{mode:u?"force":"graceful",
  ask:u
  ?"Restart "+box+"? It has stopped answering, so it is FORCE-STOPPED — killed outright — and then started. Any running session is lost."
  :"Restart "+box+"? It is stopped and started again."};}
/* Ask, then fire what was asked. One helper so both entry points — the access
   panel and the detail view — cannot drift into posting different bodies. */
function restartClick(box,d){if(boxBusy(box))return act("box:"+box,"restart",{});var p=restartPlan(box,d);if(confirm(p.ask))act("box:"+box,"restart",{box:box,mode:p.mode});}
function buildOps(){var list=document.getElementById("opslist");if(!list)return;var working=ROSTER.filter(function(u){return u.state==="working"&&dataOf(UNITID(u),u.room).cur;});
  var cc=document.getElementById("ops-count");if(cc)cc.textContent="· "+working.length;
  /* The board as a quest log (#930): who is doing what now, then what is
     queued, each a door into its member's Cell. */
  var h=working.slice(0,5).map(function(u){var d=dataOf(UNITID(u),u.room),box=UNITID(u);
    return '<div class="qi active op" data-box="'+esc(box)+'"><i>▶</i><span class="qt">'+esc(d.cur.key)+'<small><span class="u" style="color:'+ROLECOL(u)+'">'+esc(box)+'</span> · '+esc(d.kind)+' · <span class="el" data-s="'+d.cur.start+'">'+fmtDur(Math.floor(Date.now()/1000)-d.cur.start)+'</span></small></span><span class="tag">'+esc(u.room)+'</span></div>';}).join('');
  if(working.length>5)h+='<div class="qi active"><i>▶</i><span class="qt">'+(working.length-5)+' more working<small>Crew (1) lists every seat</small></span></div>';
  if(!working.length)h='<div class="qi empty">— no active sessions —</div>';
  var queued=[];ROSTER.forEach(function(u){var d=dataOf(UNITID(u),u.room);(d.queue||[]).slice(0,2).forEach(function(q){queued.push({u:u,q:q});});});
  h+=queued.slice(0,Math.max(0,5-working.length)).map(function(x){var box=UNITID(x.u);
    return '<div class="qi" data-box="'+esc(box)+'"><i>◆</i><span class="qt">'+(x.q.repo?esc(x.q.repo)+' ':'')+(/^\d+$/.test(x.q.key)?'#':'')+esc(x.q.key)+'<small>queued · '+esc(box)+'</small></span><span class="tag">'+esc(x.u.room)+'</span></div>';}).join('');
  if(queued.length>Math.max(0,5-working.length))h+='<div class="qi wait"><i>○</i><span class="qt">'+(queued.length-Math.max(0,5-working.length))+' more queued<small>across the fleet</small></span></div>';
  list.innerHTML=h;
  var bs=document.getElementById("boardsub");if(bs)bs.textContent=working.length+" working · "+queued.length+" queued";
  var fm=fleetMetric(),mr=document.getElementById("metrows");if(mr)mr.innerHTML=mrow("Longest build",fmtDur(fm.build))+mrow("Longest review",fmtDur(fm.review))+mrow("Longest triage",fmtDur(fm.triage))+mrow("Avg session",fmtDur(fm.avg));}
function tickOps(){if(VIEW!=="floor")return;var now=Math.floor(Date.now()/1000);[].forEach.call(document.querySelectorAll("#opslist .el"),function(e){e.textContent=fmtDur(now-(+e.dataset.s));});}

/* The window's size, for the panel's and the dock's widths. */
var VW=0,VH=0;
function resize(){VW=window.innerWidth;VH=window.innerHeight;}
window.addEventListener("resize",resize);
/* Once a frame: the console's top edge, for the panels that sit above it. */
function frame(){syncHudTop();requestAnimationFrame(frame);}

function refreshChrome(){
  document.getElementById("modelabel").textContent=STATE.toUpperCase();
  /* The fourth site that read "offline" and said SILENT. Same rule as the
     headline, the CRON vital and the big card: the alarm is for a box that
     should be ticking and is not (#203). */
  var stw=STATE==="offline"?stoppedWord(dataOf(BOX,ROOM)):"";
  /* Held (#898): the operator's own word — PAUSED, STOPPED, OFF DUTY. */
  if(STATE==="held")stw=heldWord(unitOf(BOX));
  document.getElementById("fl").textContent=UNIT()+" · "+(stw||(STATE==="offline"?"CRON SILENT":STATE))+"";
  var sub=document.getElementById("sub");if(sub)sub.textContent=AGENT+" · "+ROLEWORD();
  var rv=document.getElementById("room-version");if(rv)rv.textContent=(LIVEMETA&&LIVEMETA.version)||"version unavailable";
}
/* ===================== THE HUD (#930) =====================

   The floor is two scenes, each a HUD at rest over its canvas:

     the Call  the seats, with the room frame (the machine's bars, the
               fleet's status effects), the board as a quest log, the
               activity feed, and a hotbar: tabs 1–5, actions S X N U D
     the Cell  one member: its frame (vitals as bars, status effects), its
               quest log, and a hotbar: tabs 1–7, actions P R M

   A tab opens in the panel on the right (pageRoute); the scene stays live
   and clickable under it. Everything here paints from what the fleet poll,
   /api/host and /api/jobs already carry: nothing new on the wire. */
var SEL=-1, HOSTSNAP=null, HOSTSNAP_AT=0;
function sceneClass(){
  var b=document.body.classList;
  b.toggle("floor",VIEW==="floor");b.toggle("room",VIEW==="room");
  if(VIEW!=="room")b.remove("msgopen");
}
/* The party: one portrait per member, its state as the bar under it; the
   member on screen marked. Painted on both consoles. */
/* partyLabel ID U — a member's short name in the party: its id less the
   prefix every member shares, cut at a dash ("la-familia-builder" → "builder"
   in la-familia's fleet), else less its vendor ("claude-triage" → "triage"). */
function partyLabel(id,u){
  var ids=ROSTER.map(UNITID),pre=ids.length>1?ids.reduce(function(a,b){var k=0;while(k<a.length&&a[k]===b[k])k++;return a.slice(0,k);}):"";
  pre=pre.slice(0,pre.lastIndexOf("-")+1);
  if(pre&&id.length>pre.length)return id.slice(pre.length);
  return id.indexOf(u.agent+"-")===0?id.slice(u.agent.length+1):id;
}
function paintParty(){
  var cur=VIEW==="room"?BOX:"",h=ROSTER.map(function(u,i){var st=fleetState(u),id=UNITID(u);
    return '<button class="pm'+(id===cur?' on':'')+(SEL===i&&!cur?' sel':'')+'" data-i="'+i+'" title="'+esc(id)+' · '+esc(st)+'" style="--sc:'+stateDot(st)+';--vc:'+ROLECOL(u)+'"><b>'+ROLEGLYPH(u)+'</b><s>'+esc(partyLabel(id,u))+'</s><i></i></button>';}).join('');
  ["callparty","cellparty"].forEach(function(id){var el=document.getElementById(id);if(el&&el.dataset.h!==h){el.dataset.h=h;el.innerHTML=h;el.classList.toggle("dense",ROSTER.length>16);el.classList.toggle("named",ROSTER.length<=8);}});
}
/* hbar LABEL FRAC TEXT COLOUR [CLS] — one segmented bar. FRAC null draws an
   empty track: a bar for a reading the box did not give is not a zero. */
function hbar(label,frac,text,col,cls){
  var w=frac===null||frac===undefined?0:Math.max(0,Math.min(1,frac));
  return '<div class="hb" style="--c:'+col+'"><span>'+esc(label)+'</span><span class="tr'+(cls?' '+cls:'')+(frac===null||frac===undefined?' none':'')+'"><i style="width:'+Math.round(w*100)+'%"></i></span><b>'+esc(text)+'</b></div>';
}
function hcol(frac,base){return frac>0.85?"var(--bad)":base;}
function ef(kind,text,tip){return '<span class="ef '+kind+'" title="'+esc(text+(tip?": "+tip:""))+'">'+esc(text)+'</span>';}
function pollHost(force){
  if(!LIVE)return;
  if(!force&&Date.now()-HOSTSNAP_AT<20000)return;
  HOSTSNAP_AT=Date.now();
  api("/api/host").then(function(h){if(h&&h.host){HOSTSNAP=h;paintCallHUD();if(VIEW==="room")paintCellHUD();}}).catch(function(){});
}
function hostBox(box){return (HOSTSNAP&&HOSTSNAP.boxes||[]).filter(function(b){return b.box===box;})[0]||null;}
/* ---- the Call's frame and effects ---- */
function paintCallHUD(){
  var hb=document.getElementById("hostbars");if(!hb)return;
  var h="",ct=fleetCounts(),pend=0;
  if(LIVE&&HOSTSNAP&&HOSTSNAP.host){
    var H=HOSTSNAP.host,A=HOSTSNAP.allotted||{running:{},all:{}},R=A.running||{},P=H.pool;
    var cf=H.cpus?(R.cpu||0)/H.cpus:null,mf=H.memory_bytes?(R.memory_bytes||0)/H.memory_bytes:null;
    h+=hbar("cpu",cf,(R.cpu||0)+" / "+H.cpus,hcol(cf||0,"var(--cyan)"));
    h+=hbar("mem",mf,fmtBytes(R.memory_bytes||0)+" / "+fmtBytes(H.memory_bytes),hcol(mf||0,"var(--ok)"));
    if(P&&P.total_bytes){var pf=P.used_bytes/P.total_bytes;h+=hbar("pool",pf,fmtBytes(P.used_bytes)+" / "+fmtBytes(P.total_bytes),hcol(pf,"var(--amber)"));}
    pend=(HOSTSNAP.boxes||[]).filter(function(b){return b.pending;}).length;
  }else if(!LIVE){
    /* DEMO: the placeholder fleet's own weight against a placeholder host. */
    var on=ROSTER.filter(function(u){return u.state!=="offline";}).length;
    h+=hbar("cpu",on*2/16,on*2+" / 16","var(--cyan)")+hbar("mem",on*6/64,on*6+"GiB / 64GiB","var(--ok)")+hbar("pool",0.42,"212GiB / 500GiB","var(--amber)");
  }
  hb.innerHTML=h;
  var alerts=LIVE?ROSTER.filter(function(u){return alertOf(u)!=="";}).length:0,fx="";
  /* Conditions only: the stat grid above carries every count. */
  if(alerts)fx+=ef("bad",alerts+" stuck","stuck or unreachable: its seat says which");
  if(pend)fx+=ef("debuff",pend+" resizing","its line asks a size the box does not carry yet — applies at its next restart");
  if(LIVE&&HOSTSNAP&&HOSTSNAP.host&&HOSTSNAP.host.memory_bytes&&((HOSTSNAP.allotted||{}).running||{}).memory_bytes/HOSTSNAP.host.memory_bytes>0.85)fx+=ef("bad","memory tight","the running boxes hold more than 85% of the machine's memory");
  if(!fx&&ROSTER.length)fx=ef(ct.silent||ct.limited?"debuff":"buff",ct.silent||ct.limited?"needs a look":"all calm",ct.silent||ct.limited?"a silent or limited member: its seat says which":"nothing silent, limited, stuck or pending");
  document.getElementById("roomfx").innerHTML=fx;
  var runs=0;ROSTER.forEach(function(u){runs+=+dataOf(UNITID(u),u.room).today||0;});
  document.getElementById("roomruns").textContent=runs+" runs today";
  var rp=document.querySelector("#roomframe .rp");if(rp)rp.textContent=(LIVE?(homeFleet()||"fleet"):"demo fleet")+" · "+(LIVE?DECLARED:ROSTER.length)+" seats";
  var host=document.getElementById("g-host");if(host)host.classList.toggle("alert",pend>0);
  sceneClass();paintPhone();paintParty();
  pollHost(false);
}
/* ---- the Cell's frame, effects and quest log ---- */
/* paintNow D — the info plate's production bar: what the member is on now,
   how long it has run against its usual session (the median of its recent
   ones), and the state word when nothing is claimed. */
function sessionNorm(d){
  var ds=(d.sessions||[]).map(function(x){return +x.dur||0;}).filter(function(n){return n>0;}).sort(function(a,b){return a-b;});
  return ds.length?ds[Math.floor(ds.length/2)]:1800;
}
function paintNow(d){
  var el=document.getElementById("w-now");if(!el)return;
  var work=STATE==="working"&&d.cur,h;
  if(work){
    var run=Math.max(0,Math.floor(Date.now()/1000)-d.cur.start),norm=sessionNorm(d),f=Math.min(1,run/norm),long=run>norm*1.5;
    h='<div class="nl"><b>now</b><span>'+esc(d.kind)+' '+esc(d.cur.key)+'</span><em id="n-el"'+(long?' class="long" title="past one and a half times its usual session"':'')+'>'+fmtDur(run)+' / ~'+fmtDur(norm)+'</em></div><div class="nb'+(long?' long':'')+'"><i style="width:'+Math.round(f*100)+'%"></i></div>';
  }else{
    var w=STATE==="offline"?"no signal":STATE==="held"?"held":STATE==="asleep"?"asleep":d.paused?"paused":"idle · nothing claimed";
    h='<div class="nl"><b>now</b><span class="dim">'+esc(w)+'</span></div><div class="nb off"><i></i></div>';
  }
  if(el.dataset.h!==h){el.dataset.h=h;el.innerHTML=h;}
}
function paintCellHUD(){paintSpendChips();
  if(VIEW!=="room")return;
  var d=dataOf(BOX,ROOM),v=(d.vitals&&d.vitals.fields)||{},off=STATE==="offline",h="";
  var hbx=hostBox(BOX);
  var cores=v.cores!==undefined?+v.cores:(hbx&&hbx.cpu),load=v.load1!==undefined?+v.load1:null;
  if(LIVE)h+=hbar("cpu",cores&&load!==null?load/cores:null,(load!==null?load+" load · ":"")+(cores?cores+" cpu":"—"),"var(--cyan)",hbx&&hbx.pending?"ghost":"");
  else h+=hbar("cpu",off?0:STATE==="working"?0.62:0.12,STATE==="working"?"2.5 load · 4 cpu":"0.5 load · 4 cpu","var(--cyan)");
  if(v.mem_total_mb!==undefined&&v.mem_avail_mb!==undefined){var mf=1-v.mem_avail_mb/v.mem_total_mb;h+=hbar("mem",mf,(Math.round((v.mem_total_mb-v.mem_avail_mb)/102.4)/10)+" / "+(Math.round(v.mem_total_mb/102.4)/10)+"G",hcol(mf,"var(--ok)"));}
  else h+=hbar("mem",LIVE?null:0.43,LIVE?"—":"3.4 / 8G","var(--ok)");
  if(v.disk_pct!==undefined){var df=+v.disk_pct/100;h+=hbar("disk",df,(Math.round(v.disk_used_mb/102.4)/10)+" / "+(Math.round(v.disk_total_mb/102.4)/10)+"G",hcol(df,"var(--amber)"));}
  else h+=hbar("disk",LIVE?null:0.48,LIVE?"—":"14 / 30G","var(--amber)");
  var p=d.ping,sf=!LIVE?(off?0.04:0.92):!p?null:p.stale?0.35:p.ok?Math.max(0.1,1-Math.min(p.ms||0,400)/400):0.04;
  h+=hbar("signal",sf,LIVE?pingText(d):(off?"lost":"17ms"),sf!==null&&sf<0.2?"var(--bad)":"var(--violet)");
  document.getElementById("w-bars").innerHTML=h;
  var fx="";
  if(LIVE){
    var gh=d.gh,ve=d.vendor;
    fx+=ef(gh==="flowing"?"buff":gh==="missing"?"bad":"debuff",credGlyph("gh",gh),"the GitHub login: "+(gh||"unknown"));
    fx+=ef(ve==="flowing"?"buff":ve==="missing"?"bad":"debuff",credGlyph(AGENT,ve),"the "+AGENT+" login: "+(ve||"unknown"));
    if(d.integrity==="current")fx+=ef("buff","engine current","every engine file is what the recorded install shipped");
    else if(d.integrity==="modified")fx+=ef("bad","engine modified","the engine files diverge from the recorded install — crew status names them");
    else if(d.integrity==="unverified")fx+=ef("debuff","engine unverified","no readable manifest — the next upgrade records one");
    var u=unitOf(BOX);if(u&&u.model)fx+=ef("info",u.model,"the model its sessions run");
    if(hbx&&hbx.pending)fx+=ef("debuff","resize pending","its line asks "+sizeText(hbx.want)+"; it carries "+sizeText(hbx)+" — applies at its next restart");
    if(d.paused)fx+=ef("info","paused","frozen where it is: Resume (P) continues the same session");
    if(d.lock&&d.lock.stuck)fx+=ef("bad","stuck "+fmtDur(d.lock.held),stuckLine(d).replace(/<[^>]+>/g,""));
    if(d.limited)fx+=ef("bad","limited",d.note||"an operating limit");
    if(d.authfail&&d.authfail.length)fx+=ef("bad","needs login","a login failed: Logins (4)");
    if(unreachableBox(d))fx+=ef("bad","unreachable","the guest stopped answering its ping");
  }else{
    fx+=ef(off?"bad":"buff",off?"signal lost":"gh ✓")+(off?"":ef("buff",AGENT+" ✓")+ef("buff","engine current"));
  }
  document.getElementById("w-fx").innerHTML=fx;
  paintNow(d);
  paintParty();
  /* its quest log: what it is doing, what is next, what it just did */
  var q="",work=STATE==="working"&&d.cur;
  if(work)q+='<div class="qi active"><i>▶</i><span class="qt">'+esc(d.kind)+' '+esc(d.cur.key)+'<small>session <span id="q-el">'+fmtDur(Math.floor(Date.now()/1000)-d.cur.start)+'</span></small></span></div>';
  else if(off)q+='<div class="qi blocked"><i>✕</i><span class="qt">'+esc(stoppedWord(d)||"no session — the box does not answer")+'<small>'+esc(LIVE&&d.note?d.note:"restart it (R)")+'</small></span></div>';
  else if(STATE==="held")q+='<div class="qi wait"><i>■</i><span class="qt">held by the operator<small>Start lifts it</small></span></div>';
  else if(STATE==="asleep")q+='<div class="qi wait"><i>z</i><span class="qt">asleep<small>the host tick wakes it on work</small></span></div>';
  else q+='<div class="qi wait"><i>○</i><span class="qt">nothing claimed<small>awaiting the next tick</small></span></div>';
  msgList(BOX).filter(function(e){return e.state==="working"||e.state==="sending";}).forEach(function(e){q+='<div class="qi active"><i>✉</i><span class="qt">your message<small>'+esc(e.prompt.slice(0,60))+' · Messages (M)</small></span></div>';});
  (d.queue||[]).slice(0,6).forEach(function(x){q+='<div class="qi"><i>◆</i><span class="qt">'+(x.repo?esc(x.repo)+' ':'')+(/^\d+$/.test(x.key)?'#':'')+esc(x.key)+'<small>queued</small></span></div>';});
  var last=null;
  if(last)q+='<div class="qi done"><i>✓</i><span class="qt">'+(last.kind==="operator"?'answered a message · '+esc(last.out||""):esc(last.kind)+' '+esc(last.key||"")+' · '+esc(last.acted==="no"?"no-op":last.out||""))+'</span></div>';
  document.getElementById("cellquest").innerHTML='<div class="qh">Quest log <b>· '+((work?1:0)+(d.queue||[]).length)+'</b><small>'+esc(UNIT())+'</small></div>'+q;
  /* its recent sessions, newest first: the Cell's own activity feed */
  var rc="",ses=(d.sessions||[]).slice(0,10);
  ses.forEach(function(x,i){
    var cls=sessionClass(x),bad=cls==="cr"||cls==="terminal",noop=cls==="noop";
    var what=x.kind==="operator"?"answered a message":esc(x.kind)+(x.key?' '+esc(x.key):'');
    var ago=x.ago>=60?Math.floor(x.ago/60)+"h ago":(x.ago||0)+"m ago";
    rc+='<div class="qi'+(bad?' bad':noop?' noop':'')+'"'+(x.log?' data-session="'+i+'" role="button" tabindex="0" title="the transcript, in Logs (7)"':'')+'><i>'+(bad?'✕':noop?'·':'✓')+'</i><span class="qt">'+what+'<small>'+esc(noop?"no-op":(x.out||""))+(x.dur?' · '+fmtDur(x.dur):'')+'</small></span><span class="ago">'+ago+'</span></div>';
  });
  var rcEl=document.getElementById("cellrecent");
  if(rcEl)rcEl.innerHTML='<div class="qh">Recent <b>· '+(d.today||0)+' today</b><small>'+(LIVE?'from its duty log':'placeholder sessions')+'</small></div>'+(rc||'<div class="qi empty">no sessions yet</div>');
  paintCellToday(d);
  /* the hotbar's dots: what needs the operator, on the tab that fixes it */
  var bar=document.getElementById("cellbar");
  var dot={size:!!(hbx&&hbx.pending),logins:LIVE&&(d.gh==="missing"||d.vendor==="missing"||!!(d.authfail&&d.authfail.length)),settings:LIVE&&d.integrity==="modified"};
  [].forEach.call(bar.querySelectorAll("[data-tab]"),function(b){b.classList.toggle("alert",!!dot[b.dataset.tab]);});
  pollHost(false);
}
/* paintCellToday D — the Cell's day at a glance (#934): every session of the
   last 24 h as a tick on one strip, coloured by how it ended, beside how
   many, how long they usually take and what they cost. Its own sessions and
   spend; nothing new is fetched. */
function paintCellToday(d){
  var el=document.getElementById("celltoday");if(!el)return;
  var ses=(d.sessions||[]).filter(function(x){return (x.ago||0)<24*60;});
  var kind=function(x){var c=sessionClass(x);return c==="cr"||c==="terminal"?"bad":c==="noop"?"noop":"ok";};
  var n={ok:0,noop:0,bad:0};ses.forEach(function(x){n[kind(x)]++;});
  var durs=ses.map(function(x){return +x.dur||0;}).filter(function(v){return v>0;}).sort(function(a,b){return a-b;});
  var med=durs.length?durs[Math.floor(durs.length/2)]:null,m=spendOf(BOX),col={ok:"#0aac23",noop:"#5a6f86",bad:"#eb6263"};
  var strip='<div class="ctstrip" role="img" aria-label="'+ses.length+' sessions in the last 24 hours">'
    +[0,6,12,18].map(function(h){return '<i class="g" style="left:'+(h/24*100)+'%"></i>';}).join('')
    +ses.map(function(x){var at=1-Math.min(1,(x.ago||0)/(24*60)),w=Math.max(0.4,Math.min(30,(+x.dur||0)/864));
      return '<b class="'+kind(x)+'" style="left:'+(at*100-w).toFixed(2)+'%;width:'+w.toFixed(2)+'%" title="'+esc((x.kind||"")+' '+(x.key||"")+' · '+(x.out||kind(x))+(x.dur?' · '+fmtDur(x.dur):'')+' · '+((x.ago||0)>=60?Math.floor(x.ago/60)+'h':(x.ago||0)+'m')+' ago')+'"></b>';}).join('')
    +(STATE==="working"&&d.cur?'<b class="now" style="left:calc(100% - 3px)"></b>':'')+'</div>'
    +'<div class="ctax"><span>24h ago</span><span>12h</span><span>now</span></div>';
  var tot=ses.length||1;
  var split=ses.length?'<div class="ctsplit">'+["ok","noop","bad"].filter(function(k){return n[k];}).map(function(k){return '<i style="flex:'+n[k]+';background:'+col[k]+'"></i>';}).join('')+'</div>'
    +'<div class="ctleg">'+[["ok","done"],["noop","no-op"],["bad","failed"]].map(function(k){return '<span><i style="background:'+col[k[0]]+'"></i>'+k[1]+' <b>'+n[k[0]]+'</b></span>';}).join('')+'</div>':'';
  el.innerHTML='<div class="qh">Today <b>· '+ses.length+' session'+(ses.length===1?'':'s')+'</b><small>the last 24 hours</small></div>'
    +'<div class="ctnums"><div><b>'+(ses.length?Math.round(n.ok/tot*100)+'%':'—')+'</b><span>done</span></div><div><b>'+(med?fmtDur(med):'—')+'</b><span>usual length</span></div><div><b>'+(m?fmtTok(m["24h"].tokens):'—')+'</b><span>tokens</span></div></div>'
    +strip+split;
}
/* logsSummary SESSIONS — the Logs tab's header (#934): how its sessions
   ended, as one split bar, with the count and the usual length. */
function logsSummary(ses){
  if(!ses.length)return '';
  var n={ok:0,noop:0,bad:0};
  ses.forEach(function(x){var c=sessionClass(x);n[c==="cr"||c==="terminal"?"bad":c==="noop"?"noop":"ok"]++;});
  var d=ses.map(function(x){return +x.dur||0;}).filter(function(v){return v>0;}).sort(function(a,b){return a-b;});
  var col={ok:"#0aac23",noop:"#5a6f86",bad:"#eb6263"},w={ok:"done",noop:"no-op",bad:"failed"};
  return '<div class="lgsum"><div class="ctsplit">'+["ok","noop","bad"].filter(function(k){return n[k];}).map(function(k){return '<i style="flex:'+n[k]+';background:'+col[k]+'"></i>';}).join('')+'</div>'
    +'<div class="ctleg">'+["ok","noop","bad"].map(function(k){return '<span><i style="background:'+col[k]+'"></i>'+w[k]+' <b>'+n[k]+'</b></span>';}).join('')
    +'<span class="r">'+ses.length+' session'+(ses.length===1?'':'s')+(d.length?' · usually <b>'+fmtDur(d[Math.floor(d.length/2)])+'</b>':'')+'</span></div></div>';}
/* ---- hotbars ---- */
function paintHotbars(){
  [].forEach.call(document.querySelectorAll(".hotbar [data-tab]"),function(b){
    var on=document.body.classList.contains("paged")&&PAGE.tab===b.dataset.tab&&(b.closest("#cellbar")?VIEW==="room":VIEW==="floor");
    b.classList.toggle("on",on);b.setAttribute("aria-pressed",String(on));
  });
}
function openTab(tab){
  if(VIEW==="room"){
    var base="#/m/"+encodeURIComponent(BOX);
    nav(PAGE.tab===tab&&document.body.classList.contains("paged")?base:base+"/"+tab);
  }else nav(PAGE.tab===tab&&document.body.classList.contains("paged")?"#/":"#/"+tab);
}
document.querySelectorAll(".hotbar [data-tab]").forEach(function(b){b.addEventListener("click",function(){openTab(b.dataset.tab);});});
document.querySelectorAll(".hotbar .slot").forEach(function(b){if(b.title)b.dataset.hint=b.title;});
/* The Cell's command card steps through the roster, the tab kept. */
function stepMember(dir){
  if(VIEW!=="room"||ROSTER.length<2)return;
  var i=cellIndex(BOX);i=(i+dir+ROSTER.length)%ROSTER.length;
  var t=PAGE.tab&&document.body.classList.contains("paged")?"/"+PAGE.tab:"";
  nav("#/m/"+encodeURIComponent(UNITID(ROSTER[i]))+t);
}
document.getElementById("a-prev").addEventListener("click",function(){stepMember(-1);});
document.getElementById("a-next").addEventListener("click",function(){stepMember(1);});
["callparty","cellparty"].forEach(function(id){var pe=document.getElementById(id);if(pe)pe.addEventListener("click",function(e){var b=e.target.closest("[data-i]");if(!b)return;var i=+b.dataset.i,u=ROSTER[i];if(!u)return;
  if(VIEW==="room"){var t=PAGE.tab&&document.body.classList.contains("paged")?"/"+PAGE.tab:"";nav("#/m/"+encodeURIComponent(UNITID(u))+t);}else focusUnit(i);});});
document.getElementById("cellrecent").addEventListener("click",function(e){var r=e.target.closest("[data-session]");if(!r||VIEW!=="room")return;var x=(dataOf(BOX,ROOM).sessions||[])[+r.dataset.session];if(x&&x.log)openLogs(BOX,x.log,x);});
document.getElementById("cellrecent").addEventListener("keydown",function(e){if(e.key!=="Enter"&&e.key!==" ")return;var r=e.target.closest("[data-session]");if(r){e.preventDefault();r.click();}});
document.getElementById("opslist").addEventListener("click",function(e){var q=e.target.closest("[data-box]");if(q){var i=cellIndex(q.dataset.box);if(i>=0)focusUnit(i);}});
/* ---- keys: the scene in front answers ---- */
document.addEventListener("keydown",function(e){
  if(e.defaultPrevented||e.metaKey||e.ctrlKey||e.altKey)return;
  var ae=document.activeElement,typing=ae&&(/^(INPUT|TEXTAREA|SELECT)$/.test(ae.tagName)||ae.isContentEditable);
  var ov=document.getElementById("logov"),jo=document.getElementById("jobov"),ask=document.querySelector(".askbg");
  if(e.key==="Escape"){
    /* Esc peels one layer: the log overlay, the job's output, the message
       box, the panel, then the Cell back to the Call. */
    if(ov&&ov.style.display==="flex")return closeLogs();
    if(jo&&jo.style.display==="flex"){jo.style.display="none";JOBS.open="";return;}
    if(document.body.classList.contains("msgopen")){document.body.classList.remove("msgopen");if(typing)ae.blur();return;}
    if(typing)return ae.blur();
    if(document.body.classList.contains("paged"))return closePanel();
    if(VIEW==="room")return toFloor();
    SEL=-1;return;
  }
  if(typing||(ov&&ov.style.display==="flex")||(jo&&jo.style.display==="flex")||ask)return;
  if(window.innerWidth<=700)return;
  var k=e.key.toLowerCase(),bar=document.getElementById(VIEW==="room"?"cellbar":"callbar");
  var slot=bar.querySelector('[data-key="'+k+'"]');
  if(slot){e.preventDefault();if(!slot.disabled)slot.click();return;}
  if(VIEW==="room"&&(k==="["||k==="]")&&ROSTER.length>1){
    var i=cellIndex(BOX);i=(i+(k==="]"?1:-1)+ROSTER.length)%ROSTER.length;
    var t=PAGE.tab&&document.body.classList.contains("paged")?"/"+PAGE.tab:"";
    nav("#/m/"+encodeURIComponent(UNITID(ROSTER[i]))+t);return;
  }
});
/* ---- the party frame: one bar under each seat, chosen by its state ----
   A working seat shows its run so far against an hour, an idle or sleeping
   one its disk, a silent one its signal — the one number its state is about. */
function partyBar(u){
  var d=dataOf(UNITID(u),u.room),st=fleetState(u),f=d.vitals&&d.vitals.fields||{};
  var disk=f.disk_pct!==undefined?f.disk_pct/100:(LIVE?null:0.3+((strPhase(UNITID(u))*7)%5)/10);
  if(u.state==="working"&&d.cur)return ["RUN",Math.min(1,(Date.now()/1000-d.cur.start)/3600),"#f7bd4e"];
  if(st==="silent")return ["SIGNAL",0.04,"#ff5147"];
  if(st==="held")return ["HELD",1,"#8e9bb0"];
  if(st==="limited"||st==="suppressed")return ["HELD",1,"#f28b54"];
  return ["DISK",disk,disk!==null&&disk>0.85?"#ff5147":st==="asleep"?"#7f97b0":"#5fce9b"];
}
function stateDot(st){return {working:"#f7bd4e",idle:"#5fce9b",asleep:"#7f97b0",held:"#f7bd4e",suppressed:"#f28b54",limited:"#ff5147",disarmed:"#8aa0b8",silent:"#ff5147"}[st]||"#8aa0b8";}
/* ---- Host and Jobs, the Call's two new tabs ---- */
function renderHost(){
  return api("/api/host?fresh=1").then(function(h){
    if(PAGE.route!=="host")return;
    if(h&&h.host){HOSTSNAP=h;HOSTSNAP_AT=Date.now();}
    var body=document.getElementById("pagebody"),boxes=(h&&h.boxes)||[];
    body.innerHTML='<div class="pgsec prsec" id="machsec">'+hxMachine(h)+'</div>'
      +'<div class="pgsec prsec" id="pressec"><div class="wt"><span class="dot"></span>PRESSURE <span class="rosst">how much the host\'s limits slow the work</span></div><div class="regnote">reading…</div></div>'
      +'<div class="pgsec prsec" id="spendsec">'+hxHead("SPEND","every fleet on this host")+'<div class="regnote">reading…</div></div>'
      +'<div class="pgsec prsec" id="qsec">'+hxHead("THE QUEUE","the last host tick")+'<div class="regnote">reading…</div></div>'
      +'<div class="pgsec prsec" id="sentsec">'+hxHead("SENTINEL","what the instruments flag")+'<div class="regnote">reading…</div></div>'
      +'<div class="pgsec prsec" id="polsec">'+hxHead("POLICY","the host\'s, every fleet on it")+'<div class="regnote">reading…</div></div>'
      +'<div class="pgsec prsec" id="boxsec">'+hxBoxes(boxes)+'</div>';
    renderSpend();renderPressure();
    return renderPolicy();
  });
}
/* ---- spend and the sentinel on the Host tab (#941, #944) ----
   GET /api/spend is `crew usage --json`: every fleet's store, 24 h and 7 d, by
   fleet, member, kind and account, each account's limit history, and the
   sessions that died at launch. The agents run on subscription accounts, so
   the column that stops work is an account's TOKENS against the volume at
   which it last hit its limit; dollars are the rate card's reading, and a
   session on an unpriced model is counted apart, never as $0. */
var SPEND=null;
function fmtTok(n){n=+n||0;return n>=1e9?(n/1e9).toFixed(1)+"B":n>=1e6?(n/1e6).toFixed(1)+"M":n>=1e3?(n/1e3).toFixed(0)+"k":String(n);}
function fmtUsd(n,un){return (n?"$"+(+n).toFixed(2):"$0")+(un?' <span class="rosst">+'+un+' unpriced</span>':'');}
function renderSpend(){
  return Promise.all([api("/api/spend").catch(function(e){return {error:e.message};}),api("/api/sentinel").catch(function(){return {findings:[]};})]).then(function(rs){
    if(PAGE.route!=="host")return;
    var sp=rs[0]||{},fs=(rs[1]&&rs[1].findings)||[];if(!sp.error)SPEND=sp;
    var ss=document.getElementById("sentsec");if(ss)ss.innerHTML=hxSentinel(fs);
    var ps=document.getElementById("spendsec");if(!ps)return;
    if(sp.error){ps.innerHTML=hxSpend(sp);return;}
    hxPaintSpend();
  });
}
/* ---- pressure on the Host tab (#945-#948) ----
   GET /api/pressure is `crew pressure --json`: the host pass's own history
   (sched/history.sqlite, one row a tick) over a window, bucketed by hour —
   what candidates waited on, how long a reason took to wake its member,
   awake memory against the budget and what of it sat idle — beside each
   login's headroom against the week it last hit its limit. GET /api/flow is
   `crew flow --json`: merged PRs in 7 days off the engine's App, cached 15
   minutes. One axis per chart; the two hourly charts share one x so an hour
   reads straight down; every chart has its table (TABLE). */
var PRESS={hours:24,view:"chart",data:null,flow:null,hover:-1};
var PR_CAUSES=[["memory","memory","#338ced","mem"],["cpu","cpu","#e76624","cpu"],["caps","box caps","#00a888","caps"],["spend","daily tokens","#d28e05","tokens"],["limited","login limited","#e24d8b","limited"]];
var PR_CLASS=["a person waits","finishing work","new work","board sweep"];
function prDur(s){if(s==null)return "—";s=+s;return s<60?Math.round(s)+"s":s<3600?Math.round(s/60)+"m":s<172800?(s/3600).toFixed(s<36000?1:0)+"h":(s/86400).toFixed(1)+"d";}
function fmtGiB(b){return b==null?"—":(b/1073741824).toFixed(b>=10737418240?0:1)+" GiB";}
function prHourLabel(iso,days){var d=new Date(iso);var hh=("0"+d.getUTCHours()).slice(-2);
  return days?["SUN","MON","TUE","WED","THU","FRI","SAT"][d.getUTCDay()]+" "+d.getUTCDate():hh+":00";}
function renderPressure(){
  var sec=document.getElementById("pressec");if(!sec)return Promise.resolve();
  return Promise.all([api("/api/pressure?hours="+PRESS.hours).catch(function(e){return {error:e.message};}),
                      PRESS.flow?Promise.resolve(PRESS.flow):api("/api/flow").catch(function(e){return {error:e.message};})]).then(function(rs){
    if(PAGE.route!=="host")return;
    PRESS.data=rs[0]||{};PRESS.flow=rs[1]||{};
    paintPressure();
  });
}
function prTile(label,value,sub,cls){
  return '<div class="prtile'+(cls?' '+cls:'')+'"><div class="prl">'+label+'</div><div class="prv">'+value+'</div><div class="prs">'+(sub||'&nbsp;')+'</div></div>';}
function paintPressure(){
  var sec=document.getElementById("pressec");if(!sec)return;
  var p=PRESS.data||{},n=p.now,c=p.contention||{},k=p.capacity||{},hrs=p.hourly||[];
  var head='<div class="wt"><span class="dot"></span>PRESSURE <span class="rosst">how much the host\'s limits slow the work</span>'
    +'<span class="prctl" role="group" aria-label="window">'+[24,168].map(function(h){return '<button type="button" data-prh="'+h+'" class="'+(PRESS.hours===h?"on":"")+'">'+(h===24?"24 H":"7 D")+'</button>';}).join('')+'</span>'
    +'<span class="prctl" role="group" aria-label="view">'+["chart","table"].map(function(v){return '<button type="button" data-prv="'+v+'" class="'+(PRESS.view===v?"on":"")+'">'+v.toUpperCase()+'</button>';}).join('')+'</span></div>';
  if(p.error||!p.passes){
    sec.innerHTML=head+'<div class="regnote">'+(p.error?"Pressure could not be read: "+esc(p.error):"No host pass recorded in this window yet. Every host tick writes one; this fills as the host runs.")+'</div>';
    prWire(sec);return;}
  var bc=c.by_cause_s||{},top=PR_CAUSES.slice().sort(function(a,b){return (bc[b[0]]||0)-(bc[a[0]]||0);})[0];
  var heldH=c.held_box_hours||0,util=k.utilization_avg,peak=k.utilization_peak;
  var spark=prSpark(hrs);
  var tiles='<div class="prtiles">'
    +'<div class="prtile hero"><div class="prl">Box-hours held, '+(PRESS.hours===24?"24 h":"7 d")+'</div><div class="prv">'+heldH.toFixed(heldH<10?1:0)+'</div>'
      +spark+'<div class="prs">'+(heldH?'mostly <b>'+esc(top[1])+'</b> · '+prDur(bc[top[0]])+' of it':'nothing waited')+'</div></div>'
    +prTile("Held now",n?String(n.held):"—",n?(n.held?'longest <b>'+prDur(n.longest_wait_s)+'</b>':'none waiting'):'',n&&n.held?"warm":"")
    +prTile("Wake, p50",prDur(c.wake_p50_s),'p90 <b>'+prDur(c.wake_p90_s)+'</b>')
    +prTile("Budget used",util==null?"—":Math.round(util*100)+'<small>%</small>','peak <b>'+(peak==null?"—":Math.round(peak*100)+'%')+'</b>',peak!=null&&peak>1?"hot":"")
    +prTile("Idle now",n?fmtGiB(n.idle_bytes).replace(" GiB",'<small>GiB</small>'):"—",'<b>'+(k.evicted||0)+'</b> stopped for room')
    +prTile("Boot, p50",prDur(k.boot_p50_s),'<b>'+(k.boots||0)+'</b> starts')
    +'</div>';
  var body;
  if(PRESS.view==="table")body=prTable(hrs);
  else body='<div class="prcharts" id="prcharts">'
      +'<div class="prch"><div class="prct">AWAKE MEMORY <span>against the budget, by hour</span></div>'+prLegend([["awake","hour average","#338ced","area"],["peak","highest pass","#e76624","line"],["idle","held by idle boxes","#00a888","hatch"],["budget","host.conf","#8aa0b8","dash"]])+'<div class="prsvg" id="pr-mem"></div></div>'
      +'<div class="prch"><div class="prct">WAITING <span>box-minutes held, by what held them</span></div>'+prLegend(PR_CAUSES.map(function(q){return [q[1],prDur(bc[q[0]]||0),q[2],"block"];}))+'<div class="prsvg" id="pr-wait"></div></div>'
      +'<div class="prtip" id="prtip" hidden></div></div>';
  var wake=(c.wake_by_class||[]);
  var lower='<div class="prrow">'
    +'<div class="prch"><div class="prct">TIME TO WAKE <span>from a reason to its member awake</span></div><div class="prsvg" id="pr-wake"></div>'
      +'<div class="prkey"><i class="d50"></i>p50 <i class="d90"></i>p90 · log scale</div></div>'
    +'<div class="prch"><div class="prct">ACCOUNTS <span>this week against the week each last hit its limit</span></div>'+prAccounts(p.accounts||[])+'</div></div>'
    +prFlow(PRESS.flow||{});
  sec.innerHTML=head+tiles+body+lower;
  prWire(sec);
  if(PRESS.view==="chart"){prDrawHourly();}
  prDrawWake(wake);
}
function prWire(sec){
  Array.prototype.forEach.call(sec.querySelectorAll("[data-prh]"),function(b){b.onclick=function(){PRESS.hours=+b.getAttribute("data-prh");renderPressure();};});
  Array.prototype.forEach.call(sec.querySelectorAll("[data-prv]"),function(b){b.onclick=function(){PRESS.view=b.getAttribute("data-prv");paintPressure();};});
}
function prLegend(items){
  return '<div class="prleg">'+items.map(function(i){
    return '<span><i class="k-'+i[3]+'" style="--k:'+i[2]+'"></i>'+esc(i[0])+' <em>'+i[1]+'</em></span>';}).join('')+'</div>';}
function prSpark(hrs){
  var v=hrs.map(function(h){var s=0;for(var q in h.wait_s)s+=h.wait_s[q];return s;}),mx=Math.max.apply(null,v.concat([1])),W=160,H=26,bw=W/v.length;
  return '<svg class="prspark" viewBox="0 0 '+W+' '+H+'" preserveAspectRatio="none" aria-hidden="true">'+v.map(function(x,i){
    var h=x?Math.max(1.5,x/mx*H):0;return h?'<rect x="'+(i*bw+bw*0.18).toFixed(1)+'" y="'+(H-h).toFixed(1)+'" width="'+(bw*0.64).toFixed(1)+'" height="'+h.toFixed(1)+'" rx="1" fill="'+(i===v.length-1?"#5fd6ff":"#2a4258")+'"/>':'';}).join('')+'</svg>';}
function prNum(v){return Math.abs(v-Math.round(v))<1e-9?String(Math.round(v)):v.toFixed(1);}
function prScaleNice(mx){if(mx<=0)return 1;var e=Math.pow(10,Math.floor(Math.log10(mx))),f=mx/e;return (f<=1?1:f<=2?2:f<=2.5?2.5:f<=5?5:10)*e;}
function prDrawHourly(){
  var hrs=(PRESS.data||{}).hourly||[],mem=document.getElementById("pr-mem"),wt=document.getElementById("pr-wait");if(!mem||!wt||!hrs.length)return;
  var W=Math.max(280,mem.clientWidth),L=52,R=12,iw=W-L-R,n=hrs.length,bw=iw/n,days=n>48;
  function X(i){return L+bw*(i+0.5);}
  /* memory: one axis, bytes */
  var H1=156,T1=14,B1=8,ih1=H1-T1-B1,budget=0,mx=0;
  hrs.forEach(function(h){budget=Math.max(budget,h.budget_bytes||0);mx=Math.max(mx,h.peak_bytes||0);});
  var G=1073741824,top=prScaleNice(Math.max(budget*1.08,mx*1.04)/G/4)*G*4;
  function Y1(b){return T1+ih1-(b/top)*ih1;}
  var s='<svg width="'+W+'" height="'+H1+'" role="img" aria-label="Awake memory against the budget by hour"><defs><pattern id="prhatch" width="5" height="5" patternUnits="userSpaceOnUse" patternTransform="rotate(45)"><rect width="5" height="5" fill="#00a88822"/><line x1="0" y1="0" x2="0" y2="5" stroke="#00a888" stroke-width="1.6"/></pattern>'
    +'<linearGradient id="prawake" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#338ced" stop-opacity=".34"/><stop offset="1" stop-color="#338ced" stop-opacity=".04"/></linearGradient></defs>';
  for(var g=0;g<=4;g++){var v=top*g/4,y=Y1(v);s+='<line class="prgrid" x1="'+L+'" x2="'+(W-R)+'" y1="'+y.toFixed(1)+'" y2="'+y.toFixed(1)+'"/><text class="prax" x="'+(L-8)+'" y="'+(y+3.5).toFixed(1)+'" text-anchor="end">'+prNum(v/G)+(g===4?' GiB':'')+'</text>';}
  function path(key){var d="",pen=false;hrs.forEach(function(h,i){var v=h[key];if(v==null){pen=false;return;}d+=(pen?"L":"M")+X(i).toFixed(1)+" "+Y1(v).toFixed(1);pen=true;});return d;}
  function area(key){var out="",run=[];hrs.concat([{}]).forEach(function(h,i){if(h[key]==null){if(run.length){out+="M"+X(run[0]).toFixed(1)+" "+Y1(0).toFixed(1)+run.map(function(j){return "L"+X(j).toFixed(1)+" "+Y1(hrs[j][key]).toFixed(1);}).join("")+"L"+X(run[run.length-1]).toFixed(1)+" "+Y1(0).toFixed(1)+"Z";}run=[];return;}run.push(i);});return out;}
  s+='<path d="'+area("awake_bytes")+'" fill="url(#prawake)"/>'
    +'<path d="'+area("idle_bytes")+'" fill="url(#prhatch)"/>'
    +'<path d="'+path("awake_bytes")+'" fill="none" stroke="#338ced" stroke-width="2" stroke-linejoin="round" stroke-linecap="round"/>'
    +'<path d="'+path("peak_bytes")+'" fill="none" stroke="#e76624" stroke-width="2" stroke-linejoin="round" stroke-linecap="round"/>';
  var lowI=0;hrs.forEach(function(h,i){if(h.peak_bytes!=null&&(hrs[lowI].peak_bytes==null||h.peak_bytes<hrs[lowI].peak_bytes))lowI=i;});
  if(budget){var yb=Y1(budget);s+='<line x1="'+L+'" x2="'+(W-R)+'" y1="'+yb.toFixed(1)+'" y2="'+yb.toFixed(1)+'" stroke="#8aa0b8" stroke-width="1.5" stroke-dasharray="5 4"/>'
    +'<text class="prlab" x="'+X(lowI).toFixed(1)+'" y="'+(yb-7).toFixed(1)+'" text-anchor="middle">BUDGET '+fmtGiB(budget)+'</text>';}
  s+='<line id="pr-x1" class="prx" x1="0" x2="0" y1="'+T1+'" y2="'+(T1+ih1)+'" visibility="hidden"/>';
  hrs.forEach(function(h,i){if(h.awake_bytes==null)return;s+='<circle class="prdot" data-i="'+i+'" cx="'+X(i).toFixed(1)+'" cy="'+Y1(h.awake_bytes).toFixed(1)+'" r="4" visibility="hidden"/>';});
  mem.innerHTML=s+'</svg>';
  /* waiting: stacked columns, box-minutes */
  var H2=170,T2=10,B2=26,ih2=H2-T2-B2,wmx=0;
  var tot=hrs.map(function(h){var t=0;PR_CAUSES.forEach(function(q){t+=(h.wait_s||{})[q[0]]||0;});wmx=Math.max(wmx,t);return t;});
  var wtop=prScaleNice(Math.max(wmx/60,4)/4)*4;
  function Y2(m){return T2+ih2-(m/wtop)*ih2;}
  var t='<svg width="'+W+'" height="'+H2+'" role="img" aria-label="Box-minutes held by cause, by hour">';
  for(var g2=0;g2<=4;g2++){var v2=wtop*g2/4,y2=Y2(v2);t+='<line class="prgrid'+(g2?'':' base')+'" x1="'+L+'" x2="'+(W-R)+'" y1="'+y2.toFixed(1)+'" y2="'+y2.toFixed(1)+'"/><text class="prax" x="'+(L-8)+'" y="'+(y2+3.5).toFixed(1)+'" text-anchor="end">'+prNum(v2)+(g2===4?' min':'')+'</text>';}
  var cw=Math.max(2,Math.min(22,bw*0.64)),gap=bw>8?2:1;
  t+='<rect id="pr-x2" class="prband" x="0" y="'+T2+'" width="'+bw.toFixed(1)+'" height="'+ih2+'" visibility="hidden"/>';
  hrs.forEach(function(h,i){
    var y=Y2(0),segs=PR_CAUSES.filter(function(q){return ((h.wait_s||{})[q[0]]||0)>0;});
    segs.forEach(function(q,j){var m=(h.wait_s[q[0]])/60,hh=m/wtop*ih2,last=j===segs.length-1;
      var h2=Math.max(1,hh-(last?0:gap)),x=X(i)-cw/2,yy=y-hh+(last?0:gap);
      if(last&&h2>4&&cw>5){var r=Math.min(3,cw/2);t+='<path d="M'+x.toFixed(1)+' '+(yy+h2).toFixed(1)+'V'+(yy+r).toFixed(1)+'Q'+x.toFixed(1)+' '+yy.toFixed(1)+' '+(x+r).toFixed(1)+' '+yy.toFixed(1)+'H'+(x+cw-r).toFixed(1)+'Q'+(x+cw).toFixed(1)+' '+yy.toFixed(1)+' '+(x+cw).toFixed(1)+' '+(yy+r).toFixed(1)+'V'+(yy+h2).toFixed(1)+'Z" fill="'+q[2]+'"/>';}
      else t+='<rect x="'+x.toFixed(1)+'" y="'+yy.toFixed(1)+'" width="'+cw.toFixed(1)+'" height="'+h2.toFixed(1)+'" fill="'+q[2]+'"/>';
      y-=hh;});
  });
  var every=days?24:(iw/n<26?3:2);
  hrs.forEach(function(h,i){var d=new Date(h.hour);if(days?d.getUTCHours()!==0:(d.getUTCHours()%every))return;
    if(L+bw*i>W-R-(days?64:40))return;   /* NOW owns the right edge */
    t+='<line class="prtick" x1="'+(L+bw*i).toFixed(1)+'" x2="'+(L+bw*i).toFixed(1)+'" y1="'+(T2+ih2)+'" y2="'+(T2+ih2+4)+'"/><text class="prax" x="'+(L+bw*i+(days?4:0)).toFixed(1)+'" y="'+(H2-8)+'" text-anchor="'+(days?"start":"middle")+'">'+prHourLabel(h.hour,days)+'</text>';});
  t+='<text class="prax now" x="'+(W-R)+'" y="'+(H2-8)+'" text-anchor="end">NOW</text>';
  wt.innerHTML=t+'</svg>';
  /* one hover over both: the hour straight down, one tooltip */
  var box=document.getElementById("prcharts"),tip=document.getElementById("prtip");
  function at(ev){var r=mem.getBoundingClientRect(),x=ev.clientX-r.left;return Math.max(0,Math.min(n-1,Math.floor((x-L)/bw)));}
  function show(i,ev){var h=hrs[i],x1=document.getElementById("pr-x1"),x2=document.getElementById("pr-x2");
    x1.setAttribute("x1",X(i));x1.setAttribute("x2",X(i));x1.setAttribute("visibility","visible");
    x2.setAttribute("x",(L+bw*i).toFixed(1));x2.setAttribute("visibility","visible");
    Array.prototype.forEach.call(mem.querySelectorAll(".prdot"),function(d){d.setAttribute("visibility",+d.getAttribute("data-i")===i?"visible":"hidden");});
    var tw=0;PR_CAUSES.forEach(function(q){tw+=(h.wait_s||{})[q[0]]||0;});
    tip.innerHTML='<b>'+prHourLabel(h.hour,false)+(days?' · '+prHourLabel(h.hour,true):'')+' UTC</b>'
      +(h.awake_bytes==null?'<div class="dim">no host pass this hour</div>':
        '<div><i style="background:#338ced"></i>awake<span>'+fmtGiB(h.awake_bytes)+'</span></div><div><i style="background:#e76624"></i>peak<span>'+fmtGiB(h.peak_bytes)+'</span></div><div><i class="h"></i>idle<span>'+fmtGiB(h.idle_bytes)+'</span></div><div><i style="background:#8aa0b8"></i>budget<span>'+fmtGiB(h.budget_bytes)+'</span></div>')
      +'<hr>'+PR_CAUSES.filter(function(q){return ((h.wait_s||{})[q[0]]||0)>0;}).map(function(q){return '<div><i style="background:'+q[2]+'"></i>'+q[1]+'<span>'+prDur(h.wait_s[q[0]])+'</span></div>';}).join('')
      +'<div class="tot">held<span>'+(tw?prDur(tw):'nothing')+'</span></div>';
    tip.hidden=false;var br=box.getBoundingClientRect(),tx=ev.clientX-br.left+16;
    if(tx+tip.offsetWidth>br.width-4)tx=ev.clientX-br.left-tip.offsetWidth-16;
    tip.style.left=tx+"px";tip.style.top=Math.max(4,ev.clientY-br.top-tip.offsetHeight/2)+"px";}
  function hide(){tip.hidden=true;["pr-x1","pr-x2"].forEach(function(id){var e=document.getElementById(id);if(e)e.setAttribute("visibility","hidden");});
    Array.prototype.forEach.call(mem.querySelectorAll(".prdot"),function(d){d.setAttribute("visibility","hidden");});}
  [mem,wt].forEach(function(el){el.onmousemove=function(ev){show(at(ev),ev);};el.onmouseleave=hide;});
}
function prDrawWake(rows){
  var el=document.getElementById("pr-wake");if(!el)return;
  var W=Math.max(260,el.clientWidth),L=118,R=86,iw=W-L-R,rh=30,H=rows.length*rh+24;
  var ticks=[[60,"1m"],[300,"5m"],[900,"15m"],[3600,"1h"],[14400,"4h"],[43200,"12h"],[86400,"1d"]];
  var lo=Math.log(30),hi=Math.log(172800);
  function X(s){return L+(Math.log(Math.max(30,Math.min(172800,s)))-lo)/(hi-lo)*iw;}
  var s='<svg width="'+W+'" height="'+H+'" role="img" aria-label="Time to wake by class, p50 and p90">';
  ticks.forEach(function(t){var x=X(t[0]);s+='<line class="prgrid" x1="'+x.toFixed(1)+'" x2="'+x.toFixed(1)+'" y1="4" y2="'+(H-20)+'"/><text class="prax" x="'+x.toFixed(1)+'" y="'+(H-6)+'" text-anchor="middle">'+t[1]+'</text>';});
  rows.forEach(function(r,i){var y=10+i*rh+rh/2-4;
    s+='<text class="prrl" x="0" y="'+(y+4)+'">'+esc(PR_CLASS[r.class]||r.name)+'</text>';
    if(!r.n){s+='<text class="prax" x="'+L+'" y="'+(y+4)+'">no wake in this window</text>';return;}
    var a=X(r.p50_s),b=X(r.p90_s);
    s+='<line x1="'+a.toFixed(1)+'" x2="'+b.toFixed(1)+'" y1="'+y+'" y2="'+y+'" stroke="#5fd6ff" stroke-opacity=".45" stroke-width="2" stroke-linecap="round"/>'
      +'<circle cx="'+b.toFixed(1)+'" cy="'+y+'" r="4.5" fill="#080d16" stroke="#5fd6ff" stroke-width="2"><title>p90 '+prDur(r.p90_s)+'</title></circle>'
      +'<circle cx="'+a.toFixed(1)+'" cy="'+y+'" r="5" fill="#5fd6ff" stroke="#080d16" stroke-width="2"><title>p50 '+prDur(r.p50_s)+'</title></circle>'
      +'<text class="prrv" x="'+(W-2)+'" y="'+(y+4)+'" text-anchor="end"><tspan>'+prDur(r.p50_s)+'</tspan> · '+prDur(r.p90_s)+' <tspan class="n">×'+r.n+'</tspan></text>';});
  el.innerHTML=s+'</svg>';
}
function prAccounts(acc){
  if(!acc.length)return '<div class="regnote">No session on any account yet.</div>';
  return '<div class="prmeters">'+acc.map(function(a){
    var f=a.ceiling_tokens?Math.min(1,a.tokens_7d/a.ceiling_tokens):null,st=f==null?"":f>=0.9?"crit":f>=0.75?"warn":"";
    var word=st==="crit"?'<b class="st crit">● at its limit</b>':st==="warn"?'<b class="st warn">▲ near its limit</b>':'';
    return '<div class="prm '+st+'"><div class="prmh"><span class="nm">'+esc(a.account)+'</span>'+word
      +'<span class="v">'+(f==null?'<em>no limit hit yet</em> · '+fmtTok(a.tokens_7d)+' this week':Math.round(f*100)+'% <em>· '+fmtTok(a.tokens_7d)+' of '+fmtTok(a.ceiling_tokens)+'</em>')+'</span></div>'
      +'<div class="prbar'+(f==null?' none':'')+'"><i style="width:'+(f==null?0:Math.max(1.5,f*100)).toFixed(1)+'%"></i><b style="left:90%"></b></div>'
      +'<div class="prms"><span>limited <b>'+(a.limited_hours_7d||0).toFixed(1)+'h</b> in 7 d</span><span><b>'+(a.limit_hits||0)+'</b> limit hit'+(a.limit_hits===1?'':'s')+(a.last_limit?', last '+esc(String(a.last_limit).slice(5,16).replace("T"," ")):'')+'</span><span'+(a.wasted_24h?' class="bad"':'')+'><b>'+(a.wasted_24h||0)+'</b> died at launch today</span></div></div>';}).join('')+'</div>';}
function prFlow(f){
  var head='<div class="prch prflow"><div class="prct">FLOW <span>merged in the last '+(f.days||7)+' days'+((f.repos||[]).length&&Object.keys((f.repos||[]).reduce(function(o,r){o[String(r.repo).split("/")[0]]=1;return o;},{})).length===1?' · '+esc(String(f.repos[0].repo).split("/")[0]):'')+'</span></div>';
  if(f.error||!f.repos)return head+'<div class="regnote">'+(f.error?'Flow could not be read: '+esc(f.error)+'. ':'')+'It reads each fleet\'s repositories through the engine\'s GitHub App (crew engine).</div></div>';
  var mx=Math.max.apply(null,f.repos.map(function(r){return r.merged;}).concat([1]));
  /* one owner across the board: its name once, in the title, not on every row */
  var owners={};f.repos.forEach(function(r){owners[String(r.repo).split("/")[0]]=1;});var own1=Object.keys(owners).length===1;
  function row(r,tot){return '<tr'+(tot?' class="tot"':'')+'><td class="repo" title="'+esc(r.repo||"all")+'">'+esc(own1?String(r.repo||"all").replace(/^[^\/]+\//,""):(r.repo||"all"))+'</td><td class="num"><span class="mbar"><i style="width:'+(r.merged/mx*100).toFixed(1)+'%"></i></span>'+r.merged+'</td><td class="num">'+prDur(r.lead_p50_s)+'</td><td class="num">'+prDur(r.lead_p90_s)+'</td><td class="num">'+(r.rounds_avg==null?"—":(+r.rounds_avg).toFixed(1))+'</td><td class="num">'+prDur(r.ci_p50_s)+'</td><td class="num">'+(r.cost_per_merged_usd==null?"—":"$"+r.cost_per_merged_usd.toFixed(2))+'</td></tr>';}
  return head+'<div class="prtw"><table class="rostbl prtbl"><thead><tr><th>repository</th><th class="num">merged</th><th class="num" title="ready on its issue to merged">lead p50</th><th class="num">p90</th><th class="num" title="reviews per merged PR">rounds</th><th class="num">CI p50</th><th class="num" title="the fleet\'s 7-day cost per merged PR">$ / PR</th></tr></thead><tbody>'
    +f.repos.map(function(r){return row(r);}).join('')+(f.repos.length>1?row(Object.assign({repo:"all"},f.total),true):'')+'</tbody></table></div></div>';}
function prTable(hrs){
  var days=hrs.length>48;
  return '<div class="prtw"><table class="rostbl prtbl"><thead><tr><th>UTC</th><th class="num">awake GiB</th><th class="num">peak</th><th class="num">idle</th><th class="num">budget</th>'+PR_CAUSES.map(function(q){return '<th class="num" title="held on '+q[1]+'"><i class="sw" style="background:'+q[2]+'"></i>'+q[3]+'</th>';}).join('')+'</tr></thead><tbody>'
    +hrs.slice().reverse().map(function(h){return '<tr><td>'+(days?prHourLabel(h.hour,true)+' ':'')+prHourLabel(h.hour,false)+'</td><td class="num">'+[h.awake_bytes,h.peak_bytes,h.idle_bytes,h.budget_bytes].map(function(b){return fmtGiB(b).replace(" GiB","");}).join('</td><td class="num">')+'</td>'
      +PR_CAUSES.map(function(q){var v=(h.wait_s||{})[q[0]]||0;return '<td class="num'+(v?'':' z')+'">'+(v?prDur(v):'·')+'</td>';}).join('')+'</tr>';}).join('')+'</tbody></table></div>';}
window.addEventListener("resize",function(){if(PAGE.route==="host"&&PRESS.data&&document.getElementById("pressec"))paintPressure();});
/* ---- the Host tab, drawn (#934) ----
   One visual system for every section, the Pressure panel's (#945): tiles
   for the numbers that matter, a tall segmented bar for a whole split into
   parts, ranked bars for a list, one hue per fleet wherever a fleet is a
   colour (HOST_FLEET_COL, fixed by name order, never by rank), status
   colours only for state and always with an icon and a word. */
var HX_SLOTS=["#338ced","#e76624","#00a888","#d28e05","#e24d8b","#0aac23","#9887ef","#eb6263"];
var HX_FLEETS=[];
function hxFleetCol(id){if(HX_FLEETS.indexOf(id)<0){HX_FLEETS.push(id);HX_FLEETS.sort();}var i=HX_FLEETS.indexOf(id);return i<HX_SLOTS.length?HX_SLOTS[i]:"#5a6f86";}
function hxSeeFleets(ids){ids.forEach(function(i){if(HX_FLEETS.indexOf(i)<0)HX_FLEETS.push(i);});HX_FLEETS.sort();}
function hxHead(title,sub,ctl){return '<div class="wt"><span class="dot"></span>'+title+(sub?' <span class="rosst">'+sub+'</span>':'')+(ctl||'')+'</div>';}
function hxToggle(name,opts,cur){return '<span class="prctl" role="group" aria-label="'+name+'">'+opts.map(function(o){return '<button type="button" data-hx="'+name+'" data-v="'+o[0]+'" class="'+(String(cur)===String(o[0])?"on":"")+'">'+o[1]+'</button>';}).join('')+'</span>';}
function hxWire(sec,fn){Array.prototype.forEach.call(sec.querySelectorAll("[data-hx]"),function(b){b.onclick=function(){fn(b.getAttribute("data-hx"),b.getAttribute("data-v"));};});}
/* A whole split into parts: 28px blocks, each part's share printed inside when it fits. */
function hxSeg(parts,fmt,opts){opts=opts||{};var tot=parts.reduce(function(a,p){return a+(p.v||0);},0);if(!tot)return '<div class="hxseg empty"><span>nothing yet</span></div>';
  return '<div class="hxseg'+(opts.thin?' thin':'')+'" role="img" aria-label="'+esc(parts.map(function(p){return p.name+' '+fmt(p.v);}).join(', '))+'">'+parts.filter(function(p){return p.v>0;}).map(function(p){var f=p.v/tot;
    return '<i style="flex:'+p.v+';background:'+p.col+(p.hatch?';background-image:repeating-linear-gradient(45deg,#ffffff22 0 2px,transparent 2px 6px)':'')+'" title="'+esc(p.name)+' · '+esc(fmt(p.v))+' · '+Math.round(f*100)+'%">'+(!opts.thin&&f>=0.09?'<b'+(p.dark?' class="dk"':'')+'>'+(opts.label==="name"?esc(p.name):Math.round(f*100)+'%')+'</b>':'')+'</i>';}).join('')+'</div>';}
function hxLegend(parts,fmt){var tot=parts.reduce(function(a,p){return a+(p.v||0);},0)||1;
  return '<div class="prleg">'+parts.map(function(p){return '<span><i style="--k:'+p.col+'"></i>'+esc(p.name)+' <em>'+fmt(p.v)+(parts.length>1?' · '+Math.round(p.v/tot*100)+'%':'')+'</em></span>';}).join('')+'</div>';}
/* A ranked list: name, a bar against the largest, the value, a quiet note. */
function hxBars(rows,fmt,opts){opts=opts||{};var mx=Math.max.apply(null,rows.map(function(r){return r.v;}).concat([1]));var tot=rows.reduce(function(a,r){return a+r.v;},0)||1;
  return '<div class="hxbars">'+rows.map(function(r){return '<div class="hxb"><span class="n" title="'+esc(r.name)+'">'+(r.col?'<i class="sw" style="background:'+r.col+'"></i>':'')+esc(r.name)+'</span><span class="t"><i style="width:'+Math.max(r.v?1.5:0,r.v/mx*100).toFixed(1)+'%'+(r.col?';background:'+r.col:'')+'"></i></span><span class="v">'+fmt(r.v)+'</span><span class="s">'+(r.note!=null?r.note:Math.round(r.v/tot*100)+'%')+'</span></div>';}).join('')+'</div>';}
function hxAgo(iso){var t=Date.parse(iso);if(!t)return iso||"";var s=(Date.now()-t)/1000;return s<90?"just now":s<5400?Math.round(s/60)+" min ago":s<172800?Math.round(s/3600)+" h ago":Math.round(s/86400)+" d ago";}
function hxUsd(n){n=+n||0;return n>=1000?"$"+(n/1000).toFixed(1)+"k":n>=100?"$"+n.toFixed(0):"$"+n.toFixed(2);}

/* ---- THE MACHINE ---- */
function hxMachine(h){
  if(!h||h.error||!h.host)return hxHead("THE MACHINE")+'<div class="regnote">The host could not be read'+(h&&h.error?': '+esc(h.error):'')+'.</div>';
  var H=h.host,A=h.allotted||{all:{},running:{}},pool=H.pool,mem=H.memory_bytes||0,run=A.running.memory_bytes||0,boxes=h.boxes||[];
  var mp=mem?run/mem:0,cp=H.cpus?(A.running.cpu||0)/H.cpus:0,dp=pool&&pool.total_bytes?pool.used_bytes/pool.total_bytes:null;
  function gauge(label,frac,big,sub,unit,calm){var st=calm?"":frac>=1?"crit":frac>0.9?"warn":"";
    return '<div class="prtile hxg '+st+'"><div class="prl">'+label+'</div><div class="prv">'+big+(unit?'<small>'+unit+'</small>':'')+'</div>'
      +'<div class="prbar"><i style="width:'+Math.min(100,frac*100).toFixed(1)+'%"></i></div><div class="prs">'+sub+'</div></div>';}
  var tiles='<div class="hxtiles">'
    +gauge("Memory, running",mp,(run/1073741824).toFixed(0),'of <b>'+fmtBytes(mem)+'</b> · '+fmtBytes(H.memory_available_bytes)+' available',' GiB')
    +gauge("CPU, running",Math.min(cp,1),String(A.running.cpu||0),'time-shared on <b>'+H.cpus+'</b> CPUs',' cpu',true)
    +(dp==null?'<div class="prtile"><div class="prl">Disk pool</div><div class="prv">—</div><div class="prs">not readable from this account</div></div>'
      :gauge("Disk pool",dp,(pool.used_bytes/1073741824).toFixed(0),'of <b>'+fmtBytes(pool.total_bytes)+'</b> · pool '+esc(pool.name),' GiB used'))
    +'</div>';
  var running=boxes.filter(function(b){return b.state==="running"&&b.memory_bytes;});
  var parts=running.map(function(b){var role=((unitOf(b.box)||{}).room||(b.box==="planner"?"planner":"")).split(",")[0];
    return {name:b.box,v:b.memory_bytes,col:ROLE_LOOK[role]?ROLE_LOOK[role][1]:(b.member?"#4d6a86":"#3a4656")};});
  parts.push({name:"free",v:Math.max(0,mem-run),col:"#0e1826"});
  return hxHead("THE MACHINE",esc(String(H.cpus))+" cpu · "+fmtBytes(mem))+tiles
    +'<div class="prch"><div class="prct">MEMORY BY BOX <span>what each running box carries, against the host</span></div>'+hxSeg(parts,fmtBytes,{label:"name"})
    +'<div class="regnote">Allotted is not used: incus reserves neither a VM\'s memory nor its disk up front, so the sums can pass the host. Memory is the one that kills: a host out of it OOM-kills a box.</div></div>';}

/* ---- EVERY BOX ---- */
function hxBoxes(boxes){
  var run=boxes.filter(function(b){return b.state==="running";}).length;
  return hxHead("EVERY BOX",run+" of "+boxes.length+" running · what it carries, what its line asks")
    +'<div class="prtw"><table class="rostbl prtbl hxboxes"><thead><tr><th>box</th><th>state</th><th class="num">cpu</th><th class="num">memory</th><th class="num">disk</th><th>its line asks</th></tr></thead><tbody>'
    +boxes.map(function(b){var w=b.want,diff=w&&(w.cpu!==b.cpu||w.memory!==b.memory||w.disk!==b.disk);
      return '<tr class="'+(b.state==="running"?"on":"")+'"><td class="repo">'+(b.member?'<a href="#/m/'+encodeURIComponent(b.box)+'/size">'+esc(b.box)+'</a>':esc(b.box)+' <span class="hxtag">off the roster</span>')+'</td>'
        +'<td><span class="hxst '+(b.state==="running"?"run":"off")+'"><i></i>'+esc(b.state||"")+'</span></td>'
        +'<td class="num">'+esc(String(b.cpu))+'</td><td class="num">'+esc(b.memory||"")+'</td><td class="num">'+esc(b.disk||"")+'</td>'
        +'<td>'+(!w?'<span class="hxdim">—</span>':diff?esc(sizeText(w))+(b.pending?' <span class="hxtag warn">▲ pending</span>':''):'<span class="hxdim">the same</span>')+'</td></tr>';}).join('')
    +'</tbody></table></div><div class="hxnote">A member\'s size is changed on its Cell (Size, 3). A box off the roster is shown for the room it takes.</div>';}

/* ---- POLICY ---- */
var HX_POL_GROUPS=[["Capacity","what the boxes awake may share",["HOST_MEMORY_RESERVE","HOST_MEMORY_RESERVE_PCT","HOST_CPU_RATIO_PCT","HOST_DISK_RESERVE","HOST_MAX_RUNNING"]],
  ["Fairness","who goes first when there is not room",["HOST_SHARES","HOST_AGING_TICKS","HOST_MIN_STAY_TICKS","HOST_LIMITED_RETRY_S"]],
  ["The chairs","how far the planner and the mechanic act alone",["PLANNER_AUTONOMY","PLANNER_PLAN_HOUR","MECHANIC_AUTONOMY","TRUSTED_MINTERS"]],
  ["Spend","a ceiling per fleet, off unless set",["FLEET_DAILY_TOKENS"]]];
function hxPolicy(p){
  var b=p.budget||{},hm=b.host_memory_bytes||0,bm=b.memory_bytes||0,keys={};(p.keys||[]).forEach(function(k){keys[k.key]=k;});
  var seg=hxSeg([{name:"for the boxes",v:bm,col:"#338ced"},{name:"kept by the host",v:Math.max(0,hm-bm),col:"#2a3a4c",hatch:1}],fmtBytes,{label:"name"});
  function field(k){var id="pol-"+k.key,set=k.source!=="default";
    var choices={PLANNER_AUTONOMY:["propose","direct"],MECHANIC_AUTONOMY:["propose","ring1"]}[k.key];
    var input=choices?'<select id="'+id+'" data-key="'+esc(k.key)+'" data-was="'+esc(k.value)+'"'+(LIVE?'':' disabled')+'>'+choices.map(function(c){return '<option'+(k.value===c?' selected':'')+'>'+c+'</option>';}).join('')+'</select>'
      :'<input id="'+id+'" data-key="'+esc(k.key)+'" data-was="'+esc(k.value)+'" value="'+esc(k.value)+'" placeholder="none"'+(LIVE?'':' disabled')+'>';
    return '<label class="hxf'+(set?' set':'')+(k.source==="invalid"?' bad':'')+'" for="'+id+'"><span class="q">'+esc(POLICY_WORDS[k.key]||k.key)+'</span>'+input
      +'<span class="m"><code>'+esc(k.key)+'</code>'+(k.source==="invalid"?'<b class="hxtag crit">● invalid in the file: '+esc(k.written||"")+'</b>':set?'<b class="hxtag set">set</b>':'<span class="hxtag">default</span>')+'<span class="h">'+esc(k.hint||"")+'</span></span></label>';}
  return hxHead("POLICY",'the host\'s, every fleet on it · '+esc(p.file||"host.conf"))
    +'<div class="hxtiles">'
    +'<div class="prtile"><div class="prl">Memory budget</div><div class="prv">'+(bm/1073741824).toFixed(1)+'<small> GiB</small></div><div class="prs">of the host\'s <b>'+fmtBytes(hm)+'</b></div></div>'
    +'<div class="prtile"><div class="prl">CPU budget</div><div class="prv">'+esc(String(b.cpus||0))+'<small> cpu</small></div><div class="prs">shared in time on <b>'+esc(String(b.host_cpus||0))+'</b></div></div>'
    +'<div class="prtile"><div class="prl">Set in host.conf</div><div class="prv">'+(p.keys||[]).filter(function(k){return k.source!=="default";}).length+'<small> of '+(p.keys||[]).length+'</small></div><div class="prs">the rest are defaults</div></div></div>'
    +'<div class="prch"><div class="prct">THE HOST\'S MEMORY <span>the budget the scheduler fills, and what the host keeps</span></div>'+seg+'</div>'
    +'<form id="polform" class="hxpol">'+HX_POL_GROUPS.map(function(g){var ks=g[2].filter(function(k){return keys[k];});if(!ks.length)return '';
      return '<fieldset class="prch"><legend class="prct">'+g[0].toUpperCase()+' <span>'+g[1]+'</span></legend>'+ks.map(function(k){return field(keys[k]);}).join('')+'</fieldset>';}).join('')
    +'<div class="polacts"><button type="submit" class="lbtn" id="pol-save"'+(LIVE?'':' disabled')+'>Save</button><span class="cnote" id="pol-note">'+(LIVE?'The next host tick reads what you save.':'Editing needs a served page.')+'</span></div></form>';}

/* ---- THE QUEUE ---- */
function hxCauseCol(reason){var r=(reason||"").toLowerCase();
  var k=r.indexOf("memory")===0||r.indexOf("the host has")===0?"memory":r.indexOf("cpu")===0?"cpu":r.indexOf("spend")===0?"spend":r.indexOf("limited")>=0?"limited":"caps";
  return PR_CAUSES.filter(function(q){return q[0]===k;})[0];}
function hxQueue(sq,aging){
  if(!sq)return hxHead("THE QUEUE")+'<div class="regnote">No host tick has run since this host was set up.</div>';
  var m=sq.memory||{},aw=sq.awake||[],qu=sq.queue||[];hxSeeFleets(aw.map(function(a){return a.fleet;}).concat(qu.map(function(c){return c.fleet;})));
  var parts=aw.map(function(a){return {name:a.box,v:a.memory_bytes||0,col:hxFleetCol(a.fleet)};});
  var over=(m.awake_bytes||0)>(m.budget_bytes||0);
  if(!over)parts.push({name:"room left",v:Math.max(0,(m.budget_bytes||0)-(m.awake_bytes||0)),col:"#0e1826"});
  var held=qu.filter(function(c){return c.decision==="held";}).length;
  var fleets=HX_FLEETS.filter(function(f){return aw.some(function(a){return a.fleet===f;});});
  return hxHead("THE QUEUE",'the last host tick · '+hxAgo(sq.at))
    +'<div class="prch"><div class="prct">AWAKE <span>'+fmtBytes(m.awake_bytes||0)+' of the '+fmtBytes(m.budget_bytes||0)+' budget'+(over?' · <b class="hxtag crit">● over budget</b>':'')+'</span></div>'
      +hxLegend(fleets.map(function(f){return {name:f,v:aw.filter(function(a){return a.fleet===f;}).reduce(function(s,a){return s+(a.memory_bytes||0);},0),col:hxFleetCol(f)};}),fmtBytes)
      +hxSeg(parts,fmtBytes,{label:"name"})
      +'<div class="hxchips">'+aw.map(function(a){return '<span class="hxchip"><i style="background:'+hxFleetCol(a.fleet)+'"></i>'+esc(a.box)+' <em>'+(a.by_tick?esc(CLASS_WORDS[a.class]||"")+' · p'+esc(String(a.priority)):'started by hand')+'</em></span>';}).join('')+'</div></div>'
    +'<div class="prch"><div class="prct">CANDIDATES <span>'+qu.length+' in rank order · '+(qu.length-held)+' started, '+held+' held</span></div>'
    +(qu.length?'<ol class="hxq">'+qu.map(function(c){var h=c.decision==="held",cz=h?hxCauseCol(c.reason):null;
        return '<li class="'+(h?"held":"go")+'"><span class="pos">'+esc(String(c.position))+'</span>'
          +'<span class="who"><b>'+esc(c.box)+'</b><span class="hxchip sm"><i style="background:'+hxFleetCol(c.fleet)+'"></i>'+esc(c.fleet)+'</span></span>'
          +'<span class="for">'+esc(CLASS_WORDS[c.class]||"")+' <span class="hxp">p'+esc(String(c.effective))+(c.effective!==c.priority?' <em>↑ from p'+esc(String(c.priority))+'</em>':'')+'</span>'+(c.waited?' <span class="hxdim">waited '+esc(String(c.waited))+' tick'+(c.waited===1?'':'s')+'</span>':'')+'</span>'
          +'<span class="dec">'+(h?'<span class="hxtag warn">▲ held</span> <i class="sw" style="background:'+cz[2]+'"></i><span class="r">'+esc(c.reason)+'</span>':'<span class="hxtag good">▶ started</span>')+'</span>'
          +'<span class="why">'+esc(c.why).split(",").map(function(w){return '<code>'+w+'</code>';}).join('')+'</span></li>';}).join('')+'</ol>'
      :'<div class="regnote">No candidate last tick: nothing stopped had work.</div>')
    +'<div class="hxnote">Ranked by what the work is for, then its priority (priority:p0–p3; a held member gains a step every '+esc(String(aging))+' ticks), then the fleet furthest under its share. An idle box ranked clearly below is stopped to make room; one in a session never is.</div></div>';}

/* ---- SENTINEL ---- */
function hxSentinel(fs){
  var crit=fs.filter(function(f){return f.severity==="critical";}).length,warn=fs.length-crit;
  var head=hxHead("SENTINEL",'what the instruments flag',(fs.length?'<span class="hxcount">'+(crit?'<b class="hxtag crit">● '+crit+' critical</b>':'')+(warn?'<b class="hxtag warn">▲ '+warn+' warning'+(warn===1?'':'s')+'</b>':'')+'</span>':''));
  fs=fs.slice().sort(function(a,b){return (a.severity==="critical"?0:1)-(b.severity==="critical"?0:1);});
  if(!fs.length)return head+'<div class="hxquiet"><span class="ok">✓</span><div><b>All quiet.</b> The instruments flag nothing. A finding wakes the sentinel, which writes a diagnosis; one that needs action goes to the mechanic, and its remedy to Needs you.</div></div>';
  return head+'<div class="hxfinds">'+fs.map(function(f){var kind=String(f.id).split(":")[0],subj=String(f.id).slice(kind.length+1),c=f.severity==="critical";
    return '<div class="hxfind '+(c?"crit":"warn")+'"><div class="top"><span class="hxtag '+(c?"crit":"warn")+'">'+(c?"● critical":"▲ warning")+'</span><code>'+esc(kind)+'</code><b>'+esc(subj)+'</b><span class="when" title="'+esc(f.since||"")+'">'+esc(hxAgo(f.since))+'</span></div><p>'+esc(f.what||"")+'</p></div>';}).join('')+'</div>';}

/* ---- SPEND ---- */
var HX_SP={metric:"cost",win:"7d"};
var HX_MIX=[["input","input","#7fb6f5"],["output","output","#338ced"],["cache_write","cache write","#1f5fae"],["cache_read","cache read","#173c66"]];
function hxSpend(sp){
  if(!sp||sp.error)return hxHead("SPEND")+'<div class="regnote">Spend could not be read'+(sp&&sp.error?': '+esc(sp.error):'')+'.</div>';
  var M=HX_SP.metric,W=HX_SP.win,val=function(x){return M==="cost"?((x||{}).cost_usd||0):((x||{}).tokens||0);},fmt=M==="cost"?hxUsd:fmtTok;
  var T=sp.total||{},t24=T["24h"]||{},t7=T["7d"]||{},tw=T[W]||{},daily=sp.daily||[];
  hxSeeFleets((sp.by_fleet||[]).map(function(f){return f.fleet;}));
  var dv=daily.map(function(d){var s=0;for(var f in d.by_fleet)s+=val(d.by_fleet[f]);return s;});
  var cacheShare=tw.tokens?(tw.cache_read||0)/tw.tokens:null;
  var spark=(function(){var mx=Math.max.apply(null,dv.concat([1])),W2=160,H2=26,bw=W2/Math.max(1,dv.length);return '<svg class="prspark" viewBox="0 0 '+W2+' '+H2+'" preserveAspectRatio="none" aria-hidden="true">'+dv.map(function(x,i){var h=x?Math.max(1.5,x/mx*H2):0;return h?'<rect x="'+(i*bw+bw*.18).toFixed(1)+'" y="'+(H2-h).toFixed(1)+'" width="'+(bw*.64).toFixed(1)+'" height="'+h.toFixed(1)+'" rx="1" fill="'+(i===dv.length-1?"#5fd6ff":"#2a4258")+'"/>':'';}).join('')+'</svg>';})();
  var tiles='<div class="prtiles">'
    +'<div class="prtile hero"><div class="prl">'+(M==="cost"?"Cost":"Tokens")+', '+(W==="7d"?"7 days":"24 h")+'</div><div class="prv">'+fmt(val(tw))+'</div>'+spark+'<div class="prs">'+(M==="cost"?'<b>'+fmtTok(tw.tokens)+'</b> tokens':'<b>'+hxUsd(tw.cost_usd)+'</b> by the rate card')+(tw.unpriced?' · <b>'+tw.unpriced+'</b> unpriced':'')+'</div></div>'
    +prTile("Today",fmt(val(t24)),'<b>'+(t24.sessions||0)+'</b> sessions')
    +prTile("Daily mean",fmt(val(t7)/7),'over <b>7</b> days')
    +prTile("Per session",M==="cost"?hxUsd(tw.sessions?(tw.cost_usd||0)/tw.sessions:0):fmtTok(tw.sessions?(tw.tokens||0)/tw.sessions:0),'<b>'+(tw.sessions?Math.round((tw.minutes||0)/tw.sessions):0)+'</b> min each')
    +prTile("From cache",cacheShare==null?"—":Math.round(cacheShare*100)+'<small>%</small>','of tokens')
    +prTile("Unpriced",String(tw.unpriced||0),tw.unpriced?'sessions, no rate':'all priced',tw.unpriced?"warm":"")
    +'</div>';
  var fl=(sp.by_fleet||[]).map(function(f){return {name:f.fleet,v:val(f[W]),col:hxFleetCol(f.fleet)};}).sort(function(a,b){return b.v-a.v;});
  var kinds=(sp.by_kind||[]).map(function(k){return {name:k.kind,v:val(k[W])};}).sort(function(a,b){return b.v-a.v;});
  var mem=(sp.by_member||[]).map(function(m){var f=m.member.split("/")[0];return {name:m.member.split("/").slice(1).join("/")||m.member,v:val(m[W]),col:hxFleetCol(f),note:fmt(val(m[W==="7d"?"24h":"7d"]))+' '+(W==="7d"?"today":"7 d")};}).sort(function(a,b){return b.v-a.v;});
  var top=mem.slice(0,8),rest=mem.slice(8);if(rest.length)top.push({name:rest.length+" more",v:rest.reduce(function(s,r){return s+r.v;},0),note:""});
  var acc=(sp.by_account||[]).map(function(a){return {name:a.account,v:val(a[W]),note:(a.limit_hits?'<span class="hxtag warn">'+a.limit_hits+' limit hit'+(a.limit_hits===1?'':'s')+'</span>':'<span class="hxdim">no limit hit</span>')};}).sort(function(a,b){return b.v-a.v;});
  var mix=HX_MIX.map(function(q){return {name:q[1],v:tw[q[0]]||0,col:q[2],dark:false};});
  var dying=sp.dying_at_launch||[];
  return hxHead("SPEND",'every fleet on this host',hxToggle("metric",[["cost","COST"],["tokens","TOKENS"]],M)+hxToggle("win",[["24h","24 H"],["7d","7 D"]],W))
    +tiles
    +(dying.length?'<div class="hxalert"><span class="hxtag crit">● dying at launch</span>'+dying.map(function(d){return '<b>'+esc(d.box)+'</b> '+esc(d.kind)+' ×'+d.n+(d.reply?' <em>'+esc(String(d.reply).slice(0,60))+'</em>':'');}).join(' · ')+' <span class="hxdim">— spend with nothing to show for it</span></div>':'')
    +'<div class="prch"><div class="prct">BY DAY <span>'+(M==="cost"?"cost":"tokens")+' per UTC day, by fleet</span></div>'+hxLegend(fl,fmt)+'<div class="prsvg" id="hx-daily"></div></div>'
    +'<div class="prch"><div class="prct">BY FLEET <span>'+(W==="7d"?"7 days":"24 h")+'</span></div>'+hxSeg(fl,fmt)+'</div>'
    +'<div class="prrow"><div class="prch"><div class="prct">BY ROLE <span>what the work was</span></div>'+hxBars(kinds,fmt)+'</div>'
    +'<div class="prch"><div class="prct">BY MEMBER <span>top 8 · the other window beside it</span></div>'+hxBars(top,fmt)+'</div></div>'
    +'<div class="prrow"><div class="prch"><div class="prct">TOKEN MIX <span>'+fmtTok(tw.tokens)+' tokens, '+(W==="7d"?"7 days":"24 h")+'</span></div>'+hxSeg(mix,fmtTok)+hxLegend(mix,fmtTok)+'</div>'
    +'<div class="prch"><div class="prct">BY ACCOUNT <span>what stops work is a weekly limit · headroom in Pressure</span></div>'+hxBars(acc,fmt)+'</div></div>'
    +'<div class="hxnote">Cost is tokens × the rate card (shared/conf/model-prices.conf), the agents run on subscriptions, so it is a reading, not a bill. A daily token ceiling per fleet is FLEET_DAILY_TOKENS in the policy, off unless set.</div>';}
function hxDrawDaily(sp){
  var el=document.getElementById("hx-daily");if(!el||!sp)return;var daily=sp.daily||[];if(!daily.length){el.innerHTML='<div class="hxdim">no day yet</div>';return;}
  var M=HX_SP.metric,val=function(x){return M==="cost"?((x||{}).cost_usd||0):((x||{}).tokens||0);},fmt=M==="cost"?hxUsd:fmtTok;
  var W=Math.max(260,el.clientWidth),L=52,R=8,H=150,T=10,B=24,iw=W-L-R,ih=H-T-B,n=daily.length,bw=iw/n,cw=Math.min(40,bw*.58);
  var fleets=HX_FLEETS.slice(),tot=daily.map(function(d){var s=0;fleets.forEach(function(f){s+=val(d.by_fleet[f]);});return s;});
  /* the smallest nice top over the tallest day, in 3 to 5 steps */
  var mxv=Math.max.apply(null,tot.concat([1e-9])),step=prScaleNice(mxv/5),nt=Math.max(3,Math.ceil(mxv/step-1e-9)),top=step*nt;function Y(v){return T+ih-v/top*ih;}
  var s='<svg width="'+W+'" height="'+H+'" role="img" aria-label="Spend per day by fleet">';
  for(var g=0;g<=nt;g++){var v=step*g,y=Y(v);s+='<line class="prgrid'+(g?'':' base')+'" x1="'+L+'" x2="'+(W-R)+'" y1="'+y.toFixed(1)+'" y2="'+y.toFixed(1)+'"/><text class="prax" x="'+(L-8)+'" y="'+(y+3.5).toFixed(1)+'" text-anchor="end">'+(M==="cost"?"$"+prNum(v):fmtTok(v))+'</text>';}
  daily.forEach(function(d,i){var x=L+bw*i+(bw-cw)/2,y=Y(0),segs=fleets.filter(function(f){return val(d.by_fleet[f])>0;});
    segs.forEach(function(f,j){var hh=val(d.by_fleet[f])/top*ih,last=j===segs.length-1,h2=Math.max(1,hh-(last?0:2)),yy=y-hh+(last?0:2);
      if(last&&h2>4){var r=3;s+='<path d="M'+x.toFixed(1)+' '+(yy+h2).toFixed(1)+'V'+(yy+r).toFixed(1)+'Q'+x.toFixed(1)+' '+yy.toFixed(1)+' '+(x+r).toFixed(1)+' '+yy.toFixed(1)+'H'+(x+cw-r).toFixed(1)+'Q'+(x+cw).toFixed(1)+' '+yy.toFixed(1)+' '+(x+cw).toFixed(1)+' '+(yy+r).toFixed(1)+'V'+(yy+h2).toFixed(1)+'Z" fill="'+hxFleetCol(f)+'"/>';}
      else s+='<rect x="'+x.toFixed(1)+'" y="'+yy.toFixed(1)+'" width="'+cw.toFixed(1)+'" height="'+h2.toFixed(1)+'" fill="'+hxFleetCol(f)+'"/>';y-=hh;});
    var dd=new Date(d.day+"T00:00:00Z");
    s+='<text class="prax'+(i===n-1?' now':'')+'" x="'+(L+bw*(i+.5)).toFixed(1)+'" y="'+(H-8)+'" text-anchor="middle">'+(i===n-1?"TODAY":["SUN","MON","TUE","WED","THU","FRI","SAT"][dd.getUTCDay()]+" "+dd.getUTCDate())+'</text>'
      +'<rect class="hxhit" data-i="'+i+'" x="'+(L+bw*i).toFixed(1)+'" y="'+T+'" width="'+bw.toFixed(1)+'" height="'+ih+'" fill="transparent"/>';});
  el.innerHTML=s+'</svg><div class="prtip" hidden></div>';el.style.position="relative";
  var tip=el.querySelector(".prtip");
  Array.prototype.forEach.call(el.querySelectorAll(".hxhit"),function(r){
    r.onmousemove=function(ev){var d=daily[+r.getAttribute("data-i")],sum=0;
      tip.innerHTML='<b>'+esc(d.day)+' UTC</b>'+fleets.filter(function(f){return val(d.by_fleet[f])>0;}).map(function(f){sum+=val(d.by_fleet[f]);return '<div><i style="background:'+hxFleetCol(f)+'"></i>'+esc(f)+'<span>'+fmt(val(d.by_fleet[f]))+'</span></div>';}).join('')+'<div class="tot">all<span>'+fmt(sum)+'</span></div>';
      tip.hidden=false;var br=el.getBoundingClientRect(),tx=ev.clientX-br.left+14;if(tx+tip.offsetWidth>br.width)tx=ev.clientX-br.left-tip.offsetWidth-14;tip.style.left=tx+"px";tip.style.top=Math.max(0,ev.clientY-br.top-tip.offsetHeight/2)+"px";r.setAttribute("fill","#5fd6ff12");};
    r.onmouseleave=function(){tip.hidden=true;r.setAttribute("fill","transparent");};});
}
function hxPaintSpend(){var ps=document.getElementById("spendsec");if(!ps)return;ps.innerHTML=hxSpend(SPEND);hxWire(ps,function(k,v){if(k==="metric")HX_SP.metric=v;else HX_SP.win=v;hxPaintSpend();});hxDrawDaily(SPEND);}
window.addEventListener("resize",function(){if(PAGE.route==="host"&&SPEND&&document.getElementById("hx-daily"))hxDrawDaily(SPEND);});
/* A member's own spend on its Cell, and the fleet's on the Call's plate: the
   last host reading, fetched with the Host tab's or on its own each minute. */
function spendOf(box){var sp=SPEND||{};return ((sp.by_member||[]).filter(function(m){return m.member.split("/").pop()===box;})[0])||null;}
function fleetSpend(){var sp=SPEND||{},id=homeFleet();return ((sp.by_fleet||[]).filter(function(f){return f.fleet===id;})[0])||null;}
function loadSpend(){if(!LIVE)return;api("/api/spend").then(function(r){if(r&&!r.error){SPEND=r;paintSpendChips();}}).catch(function(){});}
function paintSpendChips(){
  var f=fleetSpend(),c=document.getElementById("c-spend");
  if(c)c.innerHTML=f?'<b>'+fmtTok(f["24h"].tokens)+'</b> tokens · '+fmtUsd(f["24h"].cost_usd,0)+' today':'';
  var m=VIEW==="room"?spendOf(BOX):null,w=document.getElementById("w-spend");
  /* the plate is narrow: today's tokens and the week's cost; the rest on hover */
  if(m&&!(m["24h"].tokens||m["7d"].tokens))m=null;   /* nothing spent: say nothing */
  if(w){w.innerHTML=m?'<b>'+fmtTok(m["24h"].tokens)+'</b> today · '+hxUsd(m["7d"].cost_usd)+' /wk':'';
    w.title=m?fmtTok(m["24h"].tokens)+' tokens today · '+fmtTok(m["7d"].tokens)+' this week · $'+(+m["7d"].cost_usd||0).toFixed(2)+' by the rate card'+(m["7d"].unpriced?' (+'+m["7d"].unpriced+' unpriced)':'')+' (#944)':'';}
}
setInterval(loadSpend,60000);setTimeout(loadSpend,2500);
/* ---- the host's policy and the scheduler's queue (#935, #936) ----
   GET /api/policy is `crew policy --json`: every host.conf key with its value,
   where it came from and what it takes, the budget it yields, and the last
   host pass (who is awake and why, every candidate in rank order, admitted
   or held and why). Save posts only the keys that changed; the CLI validates
   every pair before it writes any, and its refusal is shown as it said it. */
var POLICY=null;
var POLICY_WORDS={HOST_MEMORY_RESERVE:"Memory the host keeps for itself",HOST_MEMORY_RESERVE_PCT:"…plus this share of its memory (%)",
  HOST_CPU_RATIO_PCT:"CPUs shared in time, up to (%)",HOST_DISK_RESERVE:"Disk kept free on the pool",HOST_MAX_RUNNING:"At most this many awake boxes (empty: memory decides)",
  HOST_SHARES:"Shares per fleet (fleet=weight …)",HOST_AGING_TICKS:"Held ticks per priority step gained",HOST_MIN_STAY_TICKS:"A started box is not stopped for room before (ticks)",
  HOST_LIMITED_RETRY_S:"A LIMITED login with no reset is tried every (s)",PLANNER_AUTONOMY:"The planner proposes or acts",PLANNER_PLAN_HOUR:"The planner's daily plan, at (hour)",MECHANIC_AUTONOMY:"The mechanic's remedies wait for approval, or ring 1 runs at once",FLEET_DAILY_TOKENS:"Daily token ceiling per fleet (fleet=tokens …; empty: none)",
  TRUSTED_MINTERS:"Logins every triage treats as its own"};
var CLASS_WORDS=["a person waits","finishing work","new work","board sweep"];
function renderPolicy(){
  return api("/api/policy").then(function(p){
    if(PAGE.route!=="host")return;
    POLICY=p;
    var sec=document.getElementById("polsec"),q=document.getElementById("qsec");if(!sec||!q)return;
    if(!p||p.error){sec.querySelector(".regnote").textContent="The policy could not be read: "+((p&&p.error)||"no answer");q.querySelector(".regnote").textContent="";return;}
    sec.innerHTML=hxPolicy(p);
    q.innerHTML=hxQueue(p.sched,((p.keys||[]).filter(function(k){return k.key==="HOST_AGING_TICKS";})[0]||{}).value||"6");
  }).catch(function(e){var sec=document.getElementById("polsec");if(sec)sec.querySelector(".regnote").textContent="The policy could not be read: "+e.message;});
}
document.getElementById("stage").addEventListener("submit",function(e){
  var f=e.target.closest("#polform");if(!f)return;e.preventDefault();
  var set={},n=0;f.querySelectorAll("[data-key]").forEach(function(el){if(el.value!==el.dataset.was){set[el.dataset.key]=el.value;n++;}});
  var note=document.getElementById("pol-note"),btn=document.getElementById("pol-save");
  if(!n){note.textContent="Nothing changed.";return;}
  btn.disabled=true;note.textContent="Saving "+Object.keys(set).join(", ")+"…";
  fetch(apiURL("/api/policy"),{method:"POST",headers:{"Content-Type":"application/json","X-Crew-Floor":"1"},body:JSON.stringify({set:set})})
    .then(function(r){return r.json().catch(function(){return {ok:false,error:"HTTP "+r.status};});})
    .then(function(r){btn.disabled=false;
      if(!r.ok){note.textContent="Refused: "+(r.error||"no reason given");return;}
      note.textContent="Saved. The next host tick reads it.";renderPolicy();})
    .catch(function(e){btn.disabled=false;note.textContent="Not saved: "+e.message;});
});
function renderJobs(){
  pollJobs();
  return Promise.resolve().then(function(){
    if(PAGE.route!=="jobs")return;
    var body=document.getElementById("pagebody"),c=JOBS.current;
    var row=function(j){return '<tr><td>'+esc(jobDesc(j))+'</td><td>'+esc(j.fleet||"")+'</td><td>'+esc(j.state||"running")+(j.rc!==undefined&&j.rc!==null?' · exit '+esc(String(j.rc)):'')+'</td><td>'+esc(j.actor||"")+'</td><td><button class="lbtn" data-jobopen="'+esc(j.id)+'">output</button></td></tr>';};
    body.innerHTML='<div class="pgsec"><div class="wt"><span class="dot"></span>RUNNING</div>'
      +(c?'<table class="rostbl"><tbody>'+row(c)+'</tbody></table>':'<div class="hxquiet idle"><span class="ok">◇</span><div><b>No job is running.</b> These run one at a time on this host, and each one\'s plan is confirmed from its output:<div class="hxchips">'+[["U","Up"],["D","Down"],["","Create"],["","Hire"],["","Upgrade"],["","Resize"]].map(function(v){return '<span class="hxchip">'+(v[0]?'<kbd>'+v[0]+'</kbd>':'')+v[1]+'</span>';}).join('')+'</div></div></div>')+'</div>'
      +'<div class="pgsec"><div class="wt"><span class="dot"></span>RECENT</div>'
      +(JOBS.recent.length?'<table class="rostbl"><thead><tr><th>job</th><th>fleet</th><th>state</th><th>by</th><th></th></tr></thead><tbody>'+JOBS.recent.slice(0,12).map(row).join('')+'</tbody></table>':'<div class="hxdim hxnote">No job has run on this host yet.</div>')+'</div>';
    var met=document.getElementById("metbox");if(met)body.appendChild(met);
  });
}
document.getElementById("stage").addEventListener("click",function(e){var b=e.target.closest("#pagebody [data-jobopen]");if(b)openJob(b.dataset.jobopen);});
/* ---- the phone (#930): a simpler layout of the same page ---- */
function paintPhone(){
  if(!PHONEPAGE)return;
  var el=document.getElementById("phone");
  if(!el){el=document.createElement("div");el.id="phone";document.body.appendChild(el);el.addEventListener("click",onPhoneClick);}
    if(VIEW==="room"){
    var d=dataOf(BOX,ROOM);
    /* Built once per member, so a half-typed message survives every poll;
       only the readings above it and the thread repaint. */
    if(el.dataset.box!==BOX||el.dataset.view!=="room"){
      el.dataset.box=BOX;el.dataset.view="room";
      el.innerHTML='<div class="pbar2"><button data-ph="back">◀</button><b>'+esc(UNIT())+'</b><span class="ppill" id="ppill"></span></div>'
        +'<div class="plist"><div id="ptop"></div>'
        +'<div class="pcard"><div class="qh">Messages</div><div class="pthread" id="pthread"></div>'
        +'<div class="pcompose"><textarea id="pc-in" rows="2" placeholder="'+(LIVE?'Message '+esc(UNIT())+'…':'Messaging needs a served page')+'"'+(LIVE?'':' disabled')+'></textarea><button data-ph="send"'+(LIVE?'':' disabled')+'>Send</button></div><div class="cnote" id="pc-note"></div></div>'
        +'<div class="pcard quest" id="pquest"></div>'
        +'<p class="pnote2">Size, logins, scope and settings open on the desktop floor.</p></div>';
    }
    var pp=document.getElementById("ppill");pp.textContent=document.getElementById("modelabel").textContent;pp.style.color=stateDot(fleetState(ROSTER[cellIndex(BOX)]||{state:STATE}));
    document.getElementById("ptop").innerHTML='<div class="pcard">'+document.getElementById("w-bars").outerHTML.replace('id="w-bars"','')+document.getElementById("w-fx").outerHTML.replace('id="w-fx"','')+'</div>'
      +'<div class="pacts2"><button data-ph="pause"'+(LIVE?'':' disabled')+'>'+(d.paused?'▶ Resume':'❚❚ Pause')+'</button><button data-ph="stop"'+(LIVE?'':' disabled')+'>■ Stop</button><button data-ph="restart"'+(LIVE?'':' disabled')+'>↻ Restart</button><button data-ph="logs"'+(LIVE?'':' disabled')+'>▤ Logs</button></div>';
    document.getElementById("pquest").innerHTML=document.getElementById("cellquest").innerHTML;
    paintThread();
    return;
  }
  /* The phone's first level (#932): every fleet on the host, the chairs first;
     a fleet opens as its own page. */
  if(!FLEET_ID){
    el.dataset.view="fleets";el.dataset.box="";
    var CHW={planner:"the planner",sentinel:"the sentinel",mechanic:"the mechanic"};
    var fl=FLEETS&&FLEETS.fleets||[],ch=fl.filter(function(f){return f.chair;}),pr=fl.filter(function(f){return !f.chair;});
    var frow=function(f){var l=f.chair?ROLE_LOOK[f.chair]:null;return '<a class="prow" href="?f='+encodeURIComponent(f.id)+'" data-fleet="'+esc(f.id)+'"><span class="pav" style="color:'+(l?l[1]:"#8aa0b8")+';background:'+hexA(l?l[1]:"#8aa0b8",0.14)+'">'+(l?l[0]:"▦")+'</span><div><b>'+esc(f.chair?CHW[f.chair]||f.id:f.id)+'</b><small>'+f.members+' member'+(f.members===1?'':'s')+(f.schedule==="off"?' · off the host schedule':'')+'</small></div><span class="ppill" style="color:var(--cyan)">open ›</span></a>';};
    el.innerHTML='<div class="pbar2"><b>◆ every fleet</b><span class="demo-badge'+(LIVE?' live':'')+'">'+(LIVE?'◈ LIVE':'◈ …')+'</span></div>'
      +'<div class="plist">'+(fl.length?ch.map(frow).join('')+pr.map(frow).join(''):'<div class="pnote2">'+(LIVE?'No fleet on this host yet. Build one from the world on a desktop, or with <code>crew init --fleet</code>.':'Reading the host…')+'</div>')
      +'<p class="pnote2">The world, its buildings and the console open on a desktop at <a href="/" style="color:var(--cyan)">/</a>.</p></div>';
    return;
  }
  el.dataset.view="floor";el.dataset.box="";
  var rows=ROSTER.map(function(u,i){var d=dataOf(UNITID(u),u.room),st=fleetState(u),a=alertOf(u),c=ROLECOL(u),pb=partyBar(u);
    var what=u.state==="working"&&d.cur?(d.kind+" "+d.cur.key+" · "+fmtDur(Math.floor(Date.now()/1000)-d.cur.start)):st;
    return '<button class="prow" data-i="'+i+'"><span class="pav" style="color:'+c+';background:'+hexA(c,0.14)+';box-shadow:inset 0 0 0 1px '+hexA(c,0.45)+'" title="'+esc(roleOf(u)||'no single role')+'">'+ROLEGLYPH(u)+'</span><div><b>'+esc(UNITID(u))+'</b><small>'+esc(what)+'</small>'
      +hbar(pb[0].toLowerCase(),pb[1],"",pb[2])+'</div><span class="ppill" style="color:'+(a?"#ff5147":stateDot(st))+'">'+esc(a||st)+'</span></button>';}).join('');
  el.innerHTML='<div class="pbar2"><button data-ph="fleets" aria-label="every fleet">◀</button><b>'+esc(FLEET_ID)+'</b><span class="demo-badge'+(LIVE?' live':'')+'">'+(LIVE?'◈ LIVE':'◈ …')+'</span></div>'
    +'<div class="plist">'+(rows||'<div class="pnote2">No console on this floor yet.</div>')
    +'<div class="pcard quest"><div class="qh">Board</div>'+document.getElementById("opslist").innerHTML+'</div></div>'
    +'<div class="pfoot2"><button data-ph="start-all"'+(LIVE?'':' disabled')+'>▶ Start all</button><button data-ph="stop-all"'+(LIVE?'':' disabled')+'>■ Stop all</button></div>';
}
function onPhoneClick(e){
  var r=e.target.closest("[data-i]");if(r){focusUnit(+r.dataset.i);return;}
  var b=e.target.closest("[data-ph]");if(!b)return;
  var a=b.dataset.ph;
  if(a==="back")return toFloor();
  if(a==="fleets"){location.href="./";return;}
  if(a==="start-all")return document.getElementById("g-start").click();
  if(a==="stop-all")return document.getElementById("g-stop").click();
  if(a==="pause")return document.getElementById("a-pause").click();
  if(a==="restart")return document.getElementById("a-restart").click();
  if(a==="stop"){if(LIVE&&confirm("Stop "+BOX+"?\n\nHeld off, keeping its claims, until Start."))act("box:"+BOX,"power-off",{box:BOX});return;}
  if(a==="logs"&&LIVE)return openLogs(BOX,"");
  if(a==="send")return sendMsg(document.getElementById("pc-in"));
}
window.addEventListener("resize",function(){paintPhone();});
/* ---- the top of the scene: below whichever top frame is taller ---- */
function syncHudTop(){
  /* The console's top edge, once a frame: the seats and the room's art end
     above it (#930). */
  var c=document.getElementById(VIEW==="room"?"cellcon":"callcon"),r=c&&c.getBoundingClientRect();
  CONTOP=r&&r.height?r.top:VH-14;
  var m=c&&c.querySelector(".pinfo"),q=m&&m.getBoundingClientRect();
  ARTTOP=q&&q.height?q.top:CONTOP;
}
var CONTOP=0,ARTTOP=0;
setInterval(function(){if(VIEW==="room"){var e=document.getElementById("q-el"),d=dataOf(BOX,ROOM);if(e&&d.cur)e.textContent=fmtDur(Math.floor(Date.now()/1000)-d.cur.start);if(d.cur&&document.getElementById("n-el"))paintNow(d);}},1000);
/* ---- command-center wiring ---- */
buildTiles();buildOps();
/* Opened as a file there is no collector to act through, so the operator
   controls stay shown-but-disabled. Serving the page with `crew floor` is what
   turns them on — goLive() clears every .woff below. */
var CTL_TIP="Open this page with `crew floor` — a served page drives the boxes from the host.";
if(!LIVE){["g-start","g-stop","g-wake","g-up","g-down","a-pause","a-restart","c-send"].forEach(function(id){var e=document.getElementById(id);if(e){e.classList.add("woff");e.title=CTL_TIP;}});var cin=document.getElementById("c-in");if(cin){cin.disabled=true;cin.classList.add("woff");cin.placeholder="Messaging needs a served page — run: crew floor";}}
/* ===================== fleets and jobs (#814, #815) =====================

   FLEETS. A host carries several fleet definitions; this page is on one of
   them — FLEET_ID from its own URL, or the host's home fleet at `/`. The
   switcher lists the host's fleets and NAVIGATES: another fleet is another
   page, at `/f/<id>/`, so a reload keeps the fleet and two tabs on two fleets
   share nothing. "New fleet" runs the CLI's `init --fleet <id>` on the host and
   opens the empty fleet.

   JOBS. The floor runs the CLI's own verbs on the host — `up`, `up <box>`
   (Create), `hire`, `upgrade`, `down` — as ONE process at a time for the whole
   host. While one runs, the job bar says what it is (a spinner, the verb, the
   fleet, the time, the line it last printed) in every tab on every fleet, and
   every job button is held. `up` and Create show their plan (the `--dry-run`)
   first and run only when that plan is confirmed; the collector refuses a run
   that names no plan, a stale one, or one read before the roster changed. */
var FLEETS=null;
var JOBS={current:null,recent:[],open:"",lastPoll:0,dismissed:{}};
/* Unlike api(), every answer comes back with its body — a refused job (409)
   carries the sentence the operator needs, and the status beside it. */
function jobFetch(path,opts){
  return fetch(apiURL(path),opts||{}).then(function(r){
    if(r.status===401)throw new Error("unauthorized");
    return r.json().then(function(j){j=j||{};j._status=r.status;return j;},
                         function(){return {ok:false,error:"HTTP "+r.status,_status:r.status};});
  });
}
function homeFleet(){return FLEET_ID||(FLEETS&&FLEETS.home)||"";}
function loadFleets(){
  if(!LIVE)return;
  jobFetch("/api/fleets").then(function(r){if(r&&r.fleets){FLEETS=r;paintFleets();paintPhone();}}).catch(function(){});
}
function paintFleets(){
  var sel=document.getElementById("fleetsel");if(!sel||!FLEETS)return;
  var cur=homeFleet();
  /* The host's chairs (#938, #941, #942) sit above the project fleets. */
  var CHAIR_WORD={planner:"◆ the planner",sentinel:"◉ the sentinel",mechanic:"⚙ the mechanic"};
  var chairs=FLEETS.fleets.filter(function(f){return f.chair;}),proj=FLEETS.fleets.filter(function(f){return !f.chair;});
  sel.innerHTML=chairs.map(function(f){return '<option value="'+esc(f.id)+'"'+(f.id===cur?' selected':'')+' title="the host\'s '+esc(f.chair)+'">'+esc(CHAIR_WORD[f.chair]||f.chair)+'</option>';}).join('')
    +proj.map(function(f){
    return '<option value="'+esc(f.id)+'"'+(f.id===cur?' selected':'')+' title="'+f.members+' member'+(f.members===1?'':'s')
      +(f.schedule==="off"?', off the host schedule':'')+'">'+esc(f.id)+' ('+f.members+')'+(f.schedule==="off"?' ·off':'')+'</option>';
  }).join('')+'<option value="+new">+ New fleet…</option>';
  loadQueue();
  sel.style.display="";
  if(sel.parentNode)sel.parentNode.classList.add("fleets");
  sel.title="this page's fleet — switching opens that fleet's page (/f/<id>/)";
  document.title="Fleet Floor · "+cur;
}
/* ---- Needs you (#943), at the top of every fleet's dock ----
   GET /api/queue: every proposal of the planner, every remedy of the mechanic
   waiting for approval, every sentinel finding that needs a person — one list,
   newest first, each with its source. Approve labels a proposal or a remedy
   `approved` (the chair, or the host, carries it out on its next tick);
   Dismiss acknowledges a finding until it clears and opens again. Below it,
   the planner's latest decision (GET /api/planner). The foreman (0.1.5) is
   the voice of this list. */
var QUEUE=null,PLANNER=null;
var SOURCE_MARK={planner:"◆",mechanic:"⚙",sentinel:"◉"};
function loadQueue(){
  if(!LIVE)return;
  jobFetch("/api/queue").then(function(r){QUEUE=r;paintQueue();}).catch(function(){});
  jobFetch("/api/planner").then(function(r){PLANNER=r;paintQueue();}).catch(function(){});
}
function paintQueue(){
  var el=document.getElementById("plannerlog");if(!el)return;
  var items=(QUEUE&&QUEUE.items)||[],dec=PLANNER&&PLANNER.present&&(PLANNER.decisions||[])[0];
  if(!QUEUE&&!(PLANNER&&PLANNER.present)){el.style.display="none";return;}
  el.style.display="";
  el.innerHTML='<div class="qh">Needs you <b>'+esc(String(items.length))+'</b><small>planner · sentinel · mechanic</small></div>'
    +((QUEUE&&QUEUE.errors||[]).map(function(e){return '<div class="lnote">'+esc(e)+'</div>';}).join(''))
    +'<div class="olist">'+(items.length?items.map(function(it){
        var lbl=(SOURCE_MARK[it.source]||"")+' '+(it.kind==="proposal"||it.kind==="remedy"?'#'+esc(String(it.ref))+' ':'')+esc(it.title);
        var A=it.actions||[],dis=(LIVE?'':' disabled'),rf=esc(String(it.ref)),sr=esc(it.source);
        var act=A.indexOf("approve")>=0
          ?'<button class="lbtn" data-qapprove="'+rf+'" data-qsource="'+sr+'"'+dis+'>Approve</button>'
            /* #932: a planner proposal or a mechanic remedy can be turned down, with a reason, closed as not planned */
            +(A.indexOf("reject")>=0?'<button class="lbtn" data-qreject="'+rf+'" data-qsource="'+sr+'"'+dis+'>Reject</button>':'')
          :A.indexOf("retry")>=0
          /* #932: a training the world's queue stopped on: run it again, or take it back out (its seat is freed) */
          ?'<button class="lbtn" data-qretry="'+rf+'"'+dis+'>Retry</button>'+(A.indexOf("remove")>=0?'<button class="lbtn" data-qremove="'+rf+'"'+dis+'>Remove</button>':'')
          :'<button class="lbtn" data-qdismiss="'+rf+'"'+dis+'>Dismiss</button>';
        return '<div class="lprop q-'+esc(it.source)+(it.kind==="critical"?' crit':'')+'">'+(it.url?'<a href="'+esc(it.url)+'" target="_blank" rel="noopener">'+lbl+'</a>':'<span>'+lbl+'</span>')+act+'</div>';}).join('')
      :'<div class="lnote">Nothing waits on you.</div>')
    +(dec?'<div class="ldec">the planner\'s last decision: <a href="'+esc(dec.url)+'" target="_blank" rel="noopener">'+esc(dec.title)+'</a></div>':'')
    +'</div>';
}
document.addEventListener("click",function(e){
  var b=e.target.closest("#plannerlog [data-qapprove],#plannerlog [data-qdismiss]");if(!b)return;
  var approve=!!b.dataset.qapprove,ref=approve?b.dataset.qapprove:b.dataset.qdismiss,src=b.dataset.qsource||"sentinel";
  var what=approve?(src==="mechanic"?"the mechanic's remedy #"+ref+"? The host runs it once, on its next tick, and comments what happened.":"the planner's proposal #"+ref+"? The planner carries it out as written on its next wake."):"";
  if(approve&&!confirm("Approve "+what))return;
  b.disabled=true;setStatus((approve?"approving ":"dismissing ")+ref+"…",false);
  fetch(apiURL(approve?"/api/queue/approve":"/api/queue/dismiss"),{method:"POST",headers:{"Content-Type":"application/json"},
      body:JSON.stringify(approve?{source:src,ref:+ref}:{ref:ref})})
    .then(function(r){return r.json().catch(function(){return {ok:false,error:"HTTP "+r.status};});})
    .then(function(r){if(!r.ok){b.disabled=false;setStatus((approve?"not approved: ":"not dismissed: ")+(r.error||"no reason given"),true);return;}
      setStatus(approve?ref+" approved":"finding "+ref+" dismissed until it opens again",false);loadQueue();})
    .catch(function(e){b.disabled=false;setStatus("failed: "+e.message,true);});
});
/* Reject, Retry, Remove (#932): the world's routes, which want the floor's own header (WORLD_API.md, the door) */
document.addEventListener("click",function(e){
  var b=e.target.closest("#plannerlog [data-qreject],#plannerlog [data-qretry],#plannerlog [data-qremove]");if(!b)return;
  var H={"Content-Type":"application/json","X-Crew-Floor":"1"},req,done;
  if(b.dataset.qreject){var src=b.dataset.qsource,ref=b.dataset.qreject;
    var why=prompt("Reject "+(src==="mechanic"?"the mechanic's remedy":"the planner's proposal")+" #"+ref+"? It is closed as not planned, with this reason in its comment (optional):","");
    if(why===null)return;
    req=fetch("/api/queue/reject",{method:"POST",headers:H,body:JSON.stringify(why?{source:src,ref:+ref,reason:why}:{source:src,ref:+ref})});done="#"+ref+" rejected";}
  else if(b.dataset.qretry){req=fetch("/api/world/train/"+encodeURIComponent(b.dataset.qretry)+"/retry",{method:"POST",headers:H,body:"{}"});done="training restarted";}
  else{if(!confirm("Remove this training from the queue? Its seat is freed and its roster line taken back out."))return;
    req=fetch("/api/world/train/"+encodeURIComponent(b.dataset.qremove),{method:"DELETE",headers:H});done="training removed";}
  b.disabled=true;
  req.then(function(r){return r.json().catch(function(){return {ok:false,error:"HTTP "+r.status};});})
    .then(function(r){if(!r.ok){b.disabled=false;setStatus("refused: "+(r.error||"no reason given"),true);return;}setStatus(done,false);loadQueue();})
    .catch(function(e2){b.disabled=false;setStatus("failed: "+e2.message,true);});
});
function onFleetSelect(){
  var sel=document.getElementById("fleetsel"),v=sel.value;
  if(v==="+new"){sel.value=homeFleet();newFleet();return;}
  var f=((FLEETS&&FLEETS.fleets)||[]).filter(function(x){return x.id===v;})[0];
  if(f)location.href=f.url;
}
function newFleet(){
  if(jobBusy()){setStatus("one job at a time on this host: "+jobDesc(JOBS.current)+" is running",true);return;}
  var id=prompt("New fleet id — lower case letters, digits and '-', a letter first (for example: la-familia).\nIt starts with no member: add them in its Roster, then Create each one.");
  if(!id)return;id=id.trim();
  setStatus("creating fleet "+id+"…",false);
  jobFetch("/api/fleets",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({id:id})}).then(function(r){
    if(!r.ok){setStatus("new fleet refused: "+(r.error||"HTTP "+r._status),true);return;}
    location.href=r.url;
  }).catch(function(e){setStatus("new fleet failed: "+e.message,true);});
}
function jobBusy(){return !!JOBS.current;}
function jobDesc(j){return "crew "+((j&&j.argv)||[j&&j.verb]).join(" ");}
function fmtElapsed(s){s=Math.max(0,s|0);return Math.floor(s/60)+":"+("0"+(s%60)).slice(-2);}
function pollJobs(){
  if(!LIVE)return;
  JOBS.lastPoll=Date.now();
  jobFetch("/api/jobs").then(function(r){
    if(!r||r._status!==200)return;
    JOBS.current=r.current;JOBS.recent=r.recent||[];
    paintJobBar();syncJobButtons();
    if(JOBS.open)refreshJobPanel();
  }).catch(function(){});
}
function paintJobBar(){
  var bar=document.getElementById("jobbar");if(!bar)return;
  var c=JOBS.current,last=JOBS.recent[0];
  if(c){
    bar.className="jobbar run";
    bar.innerHTML='<span class="spin" aria-hidden="true"></span><b>'+esc(jobDesc(c))+'</b>'
      +'<span class="jf">fleet '+esc(c.fleet||"?")+'</span><span class="je">'+fmtElapsed(c.elapsed)+'</span>'
      +'<span class="js">'+esc(c.step||"")+'</span>'
      +(c.fleet===homeFleet()?'<button class="jbtn" data-jobopen="'+esc(c.id)+'">output</button>':'');
    bar.style.display="flex";return;
  }
  if(last&&!JOBS.dismissed[last.id]&&(Date.now()/1000-(last.ended||0))<900){
    var good=last.state==="done";
    bar.className="jobbar "+(good?"ok":"bad");
    bar.innerHTML='<span class="jmark">'+(good?"✓":"✕")+'</span><b>'+esc(jobDesc(last))+'</b>'
      +'<span class="je">exit '+esc(String(last.rc))+' · '+fmtElapsed(last.elapsed)+'</span>'
      +(last.plan&&good?'<span class="js">plan ready — open it to review and confirm</span>':'')
      +'<button class="jbtn" data-jobopen="'+esc(last.id)+'">output</button><button class="jbtn" data-jobdismiss="'+esc(last.id)+'" title="hide">✕</button>';
    bar.style.display="flex";return;
  }
  bar.style.display="none";
}
function syncJobButtons(){
  var busy=jobBusy(),tip=busy?("one job at a time on this host: "+jobDesc(JOBS.current)+" is running"):"";
  [].forEach.call(document.querySelectorAll("[data-job]"),function(e){
    e.disabled=busy;e.classList.toggle("jheld",busy);
    if(busy)e.title=tip;else if(e.dataset.tip)e.title=e.dataset.tip;
  });
}
function rosterJobButtons(m,u,saved){
  if(!saved)return '<span class="rosst">save first</span>';
  /* No unit and no completed poll yet: the standing is unknown, not "no box".
     Offering Create here would offer it for boxes that are hired. */
  if(!u&&!(LIVEMETA&&LIVEMETA.generated))return '<span class="rosst">reading the fleet…</span>';
  var st=u?rosterStanding(u):"not created",b=esc(m.box);
  /* An unhired member comes back with Hire (#898): crew hire brings its box up on duty. */
  if(u&&u.intent==="off-duty")return '<button class="lbtn jobb" data-job="hire" data-box="'+b+'" data-tip="crew hire '+b+' — back on duty">⇪ Hire</button>';
  /* Hired but disarmed, and not paused (#912): its note says crew hire arms it,
     and Upgrade keeps a box's armed state as it found it, so the row offers
     Hire beside Upgrade. A paused box is disarmed too (pausing comments the
     line out); Resume lifts that, not Hire. */
  var upg='<button class="lbtn jobb" data-job="upgrade" data-box="'+b+'" data-tip="crew upgrade '+b+'">⟳ Upgrade</button>';
  if(st==="hired"&&u&&u.disarmed&&!u.paused)return '<button class="lbtn jobb" data-job="hire" data-box="'+b+'" data-tip="crew hire '+b+' — arms its cron (it has no tick line)">⇪ Hire</button>'+upg;
  if(st==="hired")return upg;
  if(st==="not hired")return '<button class="lbtn jobb" data-job="hire" data-box="'+b+'" data-tip="crew hire '+b+'">⇪ Hire</button>';
  return '<button class="lbtn jobb" data-job="create" data-box="'+b+'" data-tip="crew up '+b+' — its plan is shown first">▶ Create</button>';
}
var JOB_ASK={
  hire:function(b){return "Hire "+b+"?\n\ncrew hire "+b+" installs this host's engine on it and arms its cron: it goes on duty.";},
  upgrade:function(b){return "Upgrade "+b+"?\n\ncrew upgrade "+b+" re-installs this host's engine on it.";},
  down:function(){return "Down this whole fleet ("+homeFleet()+")?\n\ncrew down drains every roster box of this fleet and stops it. No other fleet is touched.";}
};
function onJobButton(b){
  if(!LIVE)return;
  var verb=b.dataset.job,box=b.dataset.box||"";
  if(jobBusy()){setStatus("one job at a time on this host: "+jobDesc(JOBS.current)+" is running",true);return;}
  if(verb==="up"||verb==="create"){startJob({verb:verb,box:box,plan:true});return;}
  if(!confirm(JOB_ASK[verb](box)))return;
  startJob({verb:verb,box:box});
}
/* A plan's request, kept so its confirmation runs exactly what was planned:
   a resize carries its size, and the collector refuses any other (#922). */
var JOB_PLANS={};
var JOB_REFRESHED={};
function startJob(body){
  setStatus("starting crew "+body.verb+(body.box?" "+body.box:"")+(body.plan?" (plan)":"")+"…",false);
  return jobFetch("/api/jobs",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify(body)}).then(function(r){
    if(!r.ok){setStatus(r.error||("HTTP "+r._status),true);pollJobs();return null;}
    if(body.plan)JOB_PLANS[r.job.id]=body;
    setStatus(jobDesc(r.job)+" — running",false);
    JOBS.current={id:r.job.id,fleet:r.job.fleet,verb:r.job.verb,argv:r.job.argv,elapsed:0,step:r.job.step};
    paintJobBar();syncJobButtons();openJob(r.job.id);
    return r.job;
  }).catch(function(e){setStatus("could not start the job: "+e.message,true);});
}
function ensureJobPanel(){
  var ov=document.getElementById("jobov");if(ov)return ov;
  ov=document.createElement("div");ov.id="jobov";
  ov.innerHTML='<div class="logbox"><div class="loghd"><span id="jobttl"></span><button id="jobx">✕ close</button></div>'
    +'<div class="jobstate" id="jobstate"></div><pre class="jobout" id="jobout"></pre><div class="regacts" id="jobacts"></div></div>';
  document.body.appendChild(ov);
  ov.addEventListener("click",function(e){
    if(e.target===ov||e.target.id==="jobx"){ov.style.display="none";JOBS.open="";return;}
    var c=e.target.closest("[data-jobconfirm]");if(c)confirmPlan(c.dataset.jobconfirm,c.dataset.verb,c.dataset.box||"");
  });
  return ov;
}
function openJob(id){JOBS.open=id;ensureJobPanel().style.display="flex";refreshJobPanel();}
function refreshJobPanel(){
  var id=JOBS.open;if(!id)return;
  jobFetch("/api/jobs?id="+encodeURIComponent(id)).then(function(j){
    if(JOBS.open!==id||!j||!j.id)return;
    var run=j.state==="running";
    document.getElementById("jobttl").textContent=jobDesc(j)+" · fleet "+j.fleet+(j.plan?" · PLAN":"");
    document.getElementById("jobstate").innerHTML=run
      ?'<span class="spin" aria-hidden="true"></span> running '+fmtElapsed(j.elapsed)+' — '+esc(j.step||"")
      :'<span class="jmark '+(j.state==="done"?"ok":"bad")+'">'+(j.state==="done"?"✓":"✕")+'</span> '+(j.state==="done"?"finished":"FAILED")+' · exit '+esc(String(j.rc))+' · '+fmtElapsed(j.elapsed);
    var out=document.getElementById("jobout"),atEnd=out.scrollTop+out.clientHeight>=out.scrollHeight-8;
    out.textContent=(j.output||[]).join("\n")||(run?"(waiting for the first line…)":"(no output)");
    if(atEnd)out.scrollTop=out.scrollHeight;
    var acts=document.getElementById("jobacts");
    /* A resize that ran changed what the member page shows: read it again,
       once, when it ends (#922). */
    if(!run&&!j.plan&&j.verb==="resize"&&!JOB_REFRESHED[j.id]){
      JOB_REFRESHED[j.id]=1;
      if(PAGE.route==="member"&&PAGE.box===j.box)pageRefresh();
    }
    /* Rewritten only when it changes: the open panel refreshes every second,
       and a confirm button replaced under the pointer loses the click. */
    var ah=j.plan&&j.state==="done"&&j.rc===0
      ?'<button class="lbtn" data-jobconfirm="'+esc(j.id)+'" data-verb="'+esc(j.verb)+'" data-box="'+esc(j.box||"")+'">Run '+esc(planRunText(j))+' — as planned above</button>'
      :j.plan&&!run?'<div class="regnote">The plan did not succeed (exit '+esc(String(j.rc))+'): nothing to confirm.</div>':"";
    if(acts.dataset.html!==ah){acts.innerHTML=ah;acts.dataset.html=ah;}
  }).catch(function(){});
}
/* What a plan's confirmation runs: its argv without the --dry-run. */
function planRunText(j){
  var a=(j.argv||[]).slice();if(a[a.length-1]==="--dry-run")a.pop();
  return a.length?"crew "+a.join(" "):(j.verb==="create"?"crew up "+j.box:"crew up");
}
function confirmPlan(planId,verb,box){
  var planned=JOB_PLANS[planId],what=planned&&planned.verb==="resize"?"crew resize "+box+" as planned":verb==="up-all"?"crew up on every fleet":verb==="down-all"?"crew down on every fleet":(verb==="create"?"crew up "+box:"crew up");
  if(!confirm("Run "+what+" now, as the plan above says?\n\nThe collector refuses it if the roster changed since the plan was read."))return;
  var body={};if(planned)for(var k in planned)body[k]=planned[k];
  body.verb=verb;body.box=box;body.confirm=planId;delete body.plan;
  startJob(body);
}
document.addEventListener("click",function(e){
  var o=e.target.closest("[data-jobopen]");if(o){openJob(o.dataset.jobopen);return;}
  var d=e.target.closest("[data-jobdismiss]");if(d){JOBS.dismissed[d.dataset.jobdismiss]=1;paintJobBar();}
});
setInterval(function(){
  if(!LIVE)return;
  var fast=jobBusy()||!!JOBS.open;
  if(fast||Date.now()-JOBS.lastPoll>5000)pollJobs();
},1000);
setInterval(loadFleets,60000);
/* Fleet-wide actions. "Start/Stop all" are box lifecycle, not a mood: they
   power the roster's boxes up and down. "Wake silent" resumes a paused crontab
   and starts a stopped box — it does NOT start a model session, because a box
   whose cron is dead has no evidence anyone asked for one. */
document.getElementById("g-start").addEventListener("click",function(){if(!LIVE)return;if(confirm("Start every roster box?"))act("fleet","start-all");});
document.getElementById("g-stop").addEventListener("click",function(){if(!LIVE)return;
  askConfirm({title:"Stop every member?",ok:"Stop all",text:"Each member finishes the run it is in, then its box is drained and stopped. They keep their claims, and the host tick starts none of them until Start (or Start all).",
    check:"Force stop: end every session now",checkText:"Runs in progress are killed. The next Start resumes the interrupted work."})
  .then(function(c){if(c.ok)act("fleet","stop-all",{force:c.checked});});});
document.getElementById("g-wake").addEventListener("click",function(){if(!LIVE)return;act("fleet","wake-silent");});
document.getElementById("g-up").addEventListener("click",function(){onJobButton(this);});
document.getElementById("g-down").addEventListener("click",function(){onJobButton(this);});
document.getElementById("fleetsel").addEventListener("change",onFleetSelect);
setInterval(tickOps,1000);setInterval(updateCurrent,1000);
/* The access panel is re-rendered on every poll, so its buttons are handled by
   delegation on their widget rather than bound per render. The widget moves
   between its hold and the panel's Live tab (#930); the listener moves with it. */
var _railL=document.getElementById("w-queue");
if(_railL)_railL.addEventListener("click",function(e){
  if(!LIVE)return;
  var box=BOX,d=dataOf(BOX,ROOM);
  var pw=e.target.closest(".pw");
  if(pw){
    var on=pw.dataset.pw==="on";
    if(boxBusy(box))return act("box:"+box,on?"power-on":"power-off",{});
    if(on){act("box:"+box,"power-on",{box:box});return;}
    /* Stop is a hold, and asks once, force included (#898). */
    askConfirm(ACT_ASK["power-off"](box)).then(function(c){
      if(c.ok)act("box:"+box,"power-off",{box:box,force:c.checked});});
    return;
  }
  var b=e.target.closest(".lbtn");if(!b)return;
  if(b.id==="ac-restart"){restartClick(box,d);}
  /* Its own verb on the wire too, not a flag on power-off: the collector must
     never be able to reach a force stop except by being asked for one. */
  else if(b.id==="ac-force"){if(confirm("Force stop "+box+"? Its session is ended where it stands, and the box is stopped (killed if a graceful stop hangs). It is HELD: the host tick will not start it until you press Start."))act("box:"+box,"force-stop",{box:box});}
  else if(b.id==="ac-repo"){if(d.repo)window.open(repoURL(d.repo),"_blank","noopener");}
  else if(b.id==="ac-term"){
    /* A browser cannot open a shell into a box. Hand over the command the
       operator would type instead of pretending otherwise. */
    /* The collector's own line (#792): `box shell --user <agent> <box>` on
       box 0.11.0 and later, where a bare `box shell` would enter as root. */
    var lu=((LIVEMETA&&LIVEMETA.units)||[]).filter(function(x){return x.box===box;})[0];
    var c=(lu&&lu.shell)||("box shell "+box);
    if(navigator.clipboard&&navigator.clipboard.writeText)navigator.clipboard.writeText(c).then(function(){setStatus("copied: "+c,false);},function(){setStatus(c,false);});
    else setStatus(c,false);
  }
  else if(b.id==="ac-logs")openLogs(box,"");
  else if(b.id==="ac-reg")goto("#/member/"+encodeURIComponent(box));
});
/* Raw logs come back as text/plain from the collector, which tails them in the
   box — the page never gets shell access to a path.

   Shown in an in-page overlay, NOT window.open: the window would be opened in
   the fetch's .then(), which browsers no longer treat as user-initiated, so a
   default popup blocker eats it and the button appears to do nothing. */
function openLogs(box,file,session){
  setStatus("fetching logs…",false);
  fetch(apiURL("/api/logs?box="+encodeURIComponent(box)+(file?"&file="+encodeURIComponent(file):"")))
    .then(function(r){return r.text();})
    .then(function(txt){
      var ov=document.getElementById("logov");
      if(!ov){
        ov=document.createElement("div");ov.id="logov";
        ov.innerHTML='<div class="logbox"><div class="loghd"><span id="logttl"></span><button id="logx">✕ close</button></div><pre id="logtx"></pre></div>';
        document.body.appendChild(ov);
        ov.addEventListener("click",function(e){if(e.target===ov||e.target.id==="logx")closeLogs();});
      }
      document.getElementById("logttl").textContent=session
        ?box+" · "+session.kind+" "+session.key+" · "+session.out+" · "+fmtDur(session.dur)+" · last 500 lines"
        :box+" · "+(file||"duty.log");
      document.getElementById("logtx").textContent=txt||"(empty)";
      ov.style.display="flex";
      var tx=document.getElementById("logtx");tx.scrollTop=tx.scrollHeight;
      setStatus("logs: "+box,false);
    })
    .catch(function(e){setStatus("logs failed: "+e.message,true);});
}
function closeLogs(){var ov=document.getElementById("logov");if(ov)ov.style.display="none";}
/* ===================== the watch registries (#488) =====================

   The fleet's scope is two host files — the work registry every duty module
   is bounded by, and the extra handoff targets the notifier sweeps — and
   re-pointing one droid at a different repository used to be an ssh and
   several edits by hand. Both are editable here, fleet-wide and per box.

   AN OVERLAY, NOT A LIVE PANEL, and that is the whole reason this is not
   rendered into the rail beside VITALS. populateDash() repaints the rails on
   every poll; a textarea in there would have the operator's half-typed list
   replaced under their cursor every 15 seconds. An editor is opened, used and
   closed, so it is opened on demand and painted once.

   It reads /api/registries at OPEN time rather than from the poll cache, so
   what an operator edits is the file as it is on disk right now — a hand edit
   made in vim between two clicks is picked up, with no floor restart (D4). */
var REGS=null;
function pollRegistries(){
  if(location.protocol==="file:")return Promise.resolve(null);
  return api("/api/registries").then(function(r){REGS=r;return r;}).catch(function(){return null;});
}
/* The one summary that belongs on the always-visible cell: how many
   repositories this box watches, and whether that is the whole fleet-wide list
   or a selection from it. A box quietly narrowed to a stale slice is the
   failure this layer can introduce, so the selection is the loud half — an
   operator scanning the console must not have to open an editor to find it.

   A narrowed box reads `3/7`, never a bare `3`: the count alone cannot say
   whether a small number is a small fleet or a box somebody pointed at one
   board, and those want opposite reactions. SELECTED and not DIRTY, because a
   narrowed member is a member doing what it was asked (operator, 2026-08-29)
   — the word here is the same judgement hire_guard makes in the CLI. */
function registryRow(box){
  if(!REGS||!REGS.boxes||!REGS.boxes[box])return [];
  var c=REGS.boxes[box],sel=!c.work.inherited||!c.notify.inherited;
  function part(kind,label){
    var n=c[kind].entries.length;
    return (c[kind].inherited?n:n+"/"+REGS.fleet[kind].entries.length)+" "+label;
  }
  return [["Registry",part("work","work")+" · "+part("notify","notify")+(sel?" · SELECTED":"")]];
}
var REGKINDS=[["work","WORK REGISTRY","the boards this box works: issues, reviews, author-side duties"],
              ["notify","NOTIFY REGISTRY","extra handoff targets the operator notifier sweeps"]];
/* ===================== pages, not modals (#870) =====================

   The fleet's definition is edited on PAGES, one hash route each, so the back
   button, a reload and a pasted link all land where the operator was:

     #/members           Add member, and a card per member with its next step
     #/member/<box>      one member: lifecycle, logins, scope, edit, remove
     #/repositories      the fleet's work and notify lists, the engine's reach
     #/credentials       the engine's GitHub App (host-wide) and the pool

   An empty hash (or #/) is the floor itself. Pages are live-only: until the
   first poll answers they say so, and the route is taken again when it does.

   NOTHING NEW ON THE WIRE. Every write is an action the collector already
   has — roster-set (whole, etag-checked: adding or removing a member is the
   roster read fresh, plus or minus that line), registry-set /
   registry-override / registry-inherit, credentials-set, the pool actions,
   the jobs and the box actions — so the refusals and journals are the ones
   the overlays had.

   A poll never repaints a page: an operator half-way through typing a name or
   pasting a token keeps it. Only elements marked data-live (a member's state,
   its logins' reading, its next step) are refreshed in place. */
var PAGE={route:"",box:"",waiting:false,data:null};
var ROSTER_OPTS={agents:[],roles:[],etag:""};
var CREDS_OPTS={members:[],agents:{}};
var POOL={entries:[],members:[]};
/* The panel (#930): the pages became tabs. One panel, docked over the scene on
   the right, serves both scenes — the Call's tabs (Crew, Repositories, Vault,
   Host, Jobs) and the Cell's (Live, Health, Size, Logins, Scope, Settings,
   Logs). Each is a route, so the back button, a reload and a pasted link land
   on it:

     #/                     the Call
     #/members              Crew            #/repositories   Repositories
     #/credentials          Vault           #/host           Host
     #/jobs                 Jobs
     #/m/<box>              the Cell        #/m/<box>/<tab>  the Cell, a tab open
     #/member/<box>         the Cell's Settings (the #870 address, kept)

   A tab that is a page renders into #pagebody; Live and Logs are the console's
   own widgets, moved into the panel's panes and painted where they sit. */
var CALL_TABS=[["members","Crew","1"],["repositories","Repositories","2"],["credentials","Vault","3"],["host","Host","4"],["jobs","Jobs","5"]];
var CELL_TABS=[["live","Live","1"],["health","Health","2"],["size","Size","3"],["logins","Logins","4"],["scope","Scope","5"],["settings","Settings","6"],["logs","Logs","7"],["messages","Messages","M"]];
function pageEl(){
  var el=document.getElementById("page");
  if(el)return el;
  el=document.createElement("div");el.id="page";el.setAttribute("role","region");el.setAttribute("aria-label","panel");
  el.innerHTML='<div class="pghd"><kbd id="pgkey"></kbd><b class="pgt" id="pgtitle"></b><span class="pgsub" id="pgfleet"></span>'
    +'<button class="pgpop" id="pgpop" title="Pop out: this tab in its own window, beside the floor">↗ pop out</button>'
    +'<button class="pgx" id="pgx" title="Close (Esc)">✕ esc</button></div>'
    +'<div class="pgscroll"><div id="pagebody"></div><div class="pgpanes" id="pgpanes"></div></div>';
  document.getElementById("stage").appendChild(el);
  var body=el.querySelector("#pagebody");
  body.addEventListener("click",onPageClick);
  body.addEventListener("change",onPageChange);
  el.querySelector("#pgx").addEventListener("click",function(){if(SOLO)window.close();else closePanel();});
  /* Pop out (#930): the tab in a window of its own, the panel alone — two tabs
     side by side, or a tab beside the floor. */
  el.querySelector("#pgpop").addEventListener("click",function(){
    window.open(location.pathname+"?solo=1"+location.hash,"floor"+location.hash.replace(/[^a-z0-9]/gi,"-"),"popup,width=680,height=860");
  });
  return el;
}
function parseRoute(h){
  h=h||"";
  var m=h.match(/^#\/(members|repositories|credentials|host|jobs)\/?$/);
  if(m)return {route:m[1],box:"",tab:m[1]};
  m=h.match(/^#\/member\/([A-Za-z0-9][A-Za-z0-9._%-]*)\/?$/);
  if(m)return {route:"member",box:decodeURIComponent(m[1]),tab:"settings",cell:true};
  m=h.match(/^#\/m\/([A-Za-z0-9][A-Za-z0-9._%-]*)(?:\/(live|health|size|logins|scope|settings|logs|messages))?\/?$/);
  if(m)return {route:m[2]?"member":"",box:decodeURIComponent(m[1]),tab:m[2]||"",cell:true};
  return {route:"",box:"",tab:""};
}
/* nav H — go to a route now (the hashchange event is async, and a click that
   opens a Cell must find body.room on its next line). */
function nav(h){
  if(location.hash!==h&&!(h==="#/"&&!location.hash)){try{history.pushState(null,"",h);}catch(e){location.hash=h;return;}}
  pageRoute();
}
var SOLO=false;try{SOLO=new URLSearchParams(location.search).get("solo")==="1";}catch(e){}
if(SOLO)document.body.classList.add("solo");
function closePanel(){
  if(VIEW==="room"&&BOX)nav("#/m/"+encodeURIComponent(BOX));else nav("#/");
}
function cellIndex(box){for(var i=0;i<ROSTER.length;i++)if(UNITID(ROSTER[i])===box)return i;return -1;}
function pageRoute(){
  var r=parseRoute(location.hash),el=pageEl();
  /* The scene first. */
  if(r.cell){
    var ci=cellIndex(r.box);
    if(ci<0){
      /* Not on the grid (yet): a live page waits for its first poll; after
         that, a member with no console is reached from Crew. */
      if(!LIVE||!(LIVEMETA&&LIVEMETA.generated)){PAGE.waiting=true;PAGE.route="";document.body.classList.remove("paged");return;}
      else{PAGE.waiting=false;setStatus(r.box+" has no console on this floor — Crew lists every member",true);try{history.replaceState(null,"","#/members");}catch(e){}return pageRoute();}
    }else if(VIEW!=="room"||BOX!==r.box){focusUnitRaw(ci);}
  }else if(VIEW==="room")toFloorRaw();
  PAGE.route=r.route;PAGE.box=r.box;PAGE.tab=r.tab;
  paintHotbars();paintPhone();
  var panes=document.getElementById("pgpanes");
  if(r.route)el.dataset.tab=r.tab;else el.removeAttribute("data-tab");
  if(!r.route){
    /* Leaving a page forgets what was typed into a secret field. */
    [].forEach.call(el.querySelectorAll('input[type="password"],textarea'),function(i){i.value="";});
    document.body.classList.remove("paged");parkPanes();return;
  }
  document.body.classList.add("paged");
  var tabs=r.cell?CELL_TABS:CALL_TABS,tt=tabs.filter(function(t){return t[0]===r.tab;})[0]||tabs[0];
  document.getElementById("pgkey").textContent=tt[2];
  document.getElementById("pgtitle").textContent=tt[1];
  document.getElementById("pgfleet").textContent=r.cell?r.box:WORLDPAGE?(FLEET_ID||"every fleet"):(homeFleet()||"fleet");
  var body=document.getElementById("pagebody");
  body.removeAttribute("data-tab");
  /* Live and Logs: the console's own widgets. */
  if(r.cell&&(r.tab==="live"||r.tab==="logs"||r.tab==="messages")){
    parkPanes();el.dataset.src="panes";
    var pane=document.querySelector('#cellhold .pane[data-pane="'+r.tab+'"]');
    if(pane)panes.appendChild(pane);
    if(r.tab==="messages"){paintThread();var ci=document.getElementById("c-in");if(ci&&!ci.disabled&&window.innerWidth>700)setTimeout(function(){ci.focus();},0);}
    PAGE.waiting=false;return;
  }
  parkPanes();el.dataset.src="body";
  if(!LIVE){
    PAGE.waiting=true;
    body.innerHTML='<div class="regnote">reading the fleet… '+esc(tt[1])+' is live-only: it opens once the collector answers (<code>crew floor</code>).</div>';
    return;
  }
  PAGE.waiting=false;
  body.innerHTML='<div class="regnote">reading…</div>';
  if(r.cell)body.dataset.tab=r.tab;
  var fn={members:renderMembers,member:renderMember,repositories:renderRepositories,credentials:renderCredentials,host:renderHost,jobs:renderJobs}[r.route];
  return fn(r.box).catch(function(e){
    if(PAGE.route===r.route&&PAGE.box===r.box)
      body.innerHTML='<div class="regnote"><b>could not read this page</b>: '+esc((e&&e.message)||e||"no answer")+'</div>';
  });
}
/* The Live and Logs panes go back to their hold when the panel shows
   something else: they are painted every poll wherever they sit. */
function parkPanes(){
  var hold=document.getElementById("cellhold"),panes=document.getElementById("pgpanes");
  if(!hold||!panes)return;
  [].slice.call(panes.querySelectorAll(":scope > .pane")).forEach(function(p){hold.appendChild(p);});
  var met=document.getElementById("metbox"),mh=document.getElementById("hold");
  if(met&&mh&&met.parentNode!==mh&&!(PAGE.route==="jobs"))mh.appendChild(met);
}
/* After a write that succeeded: the page read again from the host. */
function pageRefresh(){return PAGE.route?(pageRoute()||Promise.resolve()):Promise.resolve();}
/* ---- every write says its verdict BESIDE ITS CONTROL (#874 finding) ---------
   A refusal only in the status line read as success on dev-server-1: the
   operator saw the page unchanged and took it for saved. So each write's
   answer lands in a .pgverdict at the control — the reason in red with the
   input kept as typed, or what was done in green on the re-read page — and
   the status line keeps saying it too. */
function replyWhy(r){
  if(r===null)return "not sent — another action holds it (the status line names it)";
  if(!r)return "no answer — nothing known to have changed";
  var bad=(r.results||[]).filter(function(x){return x.ok===false;});
  if(bad.length)return (bad[0].box?bad[0].box+": ":"")+(bad[0].out||"refused");
  return r.error||((r.lines&&r.lines.join(" · "))||"refused");
}
function pgSay(scope,r,okText){
  if(!scope)return;
  var v=null;
  for(var i=0;i<scope.children.length;i++)if(scope.children[i].classList.contains("pgverdict")){v=scope.children[i];break;}
  if(!v){v=document.createElement("div");v.className="pgverdict";v.setAttribute("role","status");scope.appendChild(v);}
  var ok=!!(r&&r.ok);
  v.textContent=ok?okText:"refused — "+replyWhy(r);
  if(!ok)setStatus(v.textContent,true);
  v.classList.toggle("bad",!ok);v.classList.toggle("good",ok);
}
/* A write's answer: refused → said at SCOPE, nothing repainted (the input
   stays as typed); done → the page re-read, then said at the scope FIND
   names on the fresh page. */
function pgAfter(r,scope,find,okText){
  if(!(r&&r.ok)){pgSay(scope,r,okText);return r;}
  return pageRefresh().then(function(){
    var el=find?document.querySelector(find):null;
    if(el&&el.tagName==="BUTTON")el=el.parentNode;
    pgSay(el,r,okText);return r;});
}
function goto(h){nav(h);}
window.addEventListener("hashchange",pageRoute);
window.addEventListener("popstate",pageRoute);
function unitOf(box){return ((LIVEMETA&&LIVEMETA.units)||[]).filter(function(u){return u.box===box;})[0]||null;}
function rosterStanding(u){
  if(!u)return "new";
  if(u.hired==="yes")return "hired";
  if(/not created|inventory/.test(u.note||""))return "not created";
  return u.hired==="no"?"not hired":"";
}
/* The roles a line saves, in the order the LINE was written: the box sources
   its roles in that order and the last one's figures win, so a hand-written
   `triage,builder` saved back as `builder,triage` on an unrelated save would
   re-size the box (#763 round 4). A newly ticked role is appended; an unticked
   one is dropped; one the editor cannot show (not a shipped role) is kept as
   written, for the collector to refuse by name rather than drop silently. */
function rosterRoles(written,offered,checked){
  var on={},shown={};checked.forEach(function(x){on[x]=1;});offered.forEach(function(x){shown[x]=1;});
  var out=written.filter(function(x){return on[x]||!shown[x];});
  checked.forEach(function(x){if(out.indexOf(x)<0)out.push(x);});
  return out;
}
/* A roster line as roster-set takes it, its roles in the order written. */
function rosterLine(m){
  return {box:m.box,agent:m.agent,roles:(m.room||"").split(",").filter(Boolean),from:m.from||"",creds:m.creds||"",model:m.model||"",size:m.size||""};
}
/* A member's model (#915): what its profile offers, and the one it runs when
   its roster line names none. A profile offering nothing runs its CLI's own. */
function modelInfo(agent){return (ROSTER_OPTS&&ROSTER_OPTS.models&&ROSTER_OPTS.models[agent])||{models:[],"default":""};}
function modelLabel(m){
  var i=modelInfo(m.agent);
  if(!i.models.length)return "";
  return m.model?m.model:(i["default"]?i["default"]+" (default)":"default");
}
function modelSelect(k,agent,cur){
  var i=modelInfo(agent);
  if(!i.models.length)return '<span class="rosst" data-k="'+k+'-none">'+esc(agent)+' offers no choice: its CLI\'s own default</span>';
  return '<select class="rosin" data-k="'+k+'"><option value="">default'+(i["default"]?' ('+esc(i["default"])+')':'')+'</option>'
    +i.models.map(function(x){return '<option value="'+esc(x)+'"'+(x===cur?' selected':'')+'>'+esc(x)+'</option>';}).join('')+'</select>';
}
/* A roster write: the file read FRESH (its etag is what it is now), changed by
   EDIT, saved whole. A roster edited elsewhere since is refused by the etag. */
function rosterWrite(edit){
  return api("/api/roster").then(function(r){
    if(!r||!r.members)throw new Error("could not read the roster");
    var members=edit(r.members.map(rosterLine),r);
    if(!members)return null;
    return act("ov:roster","roster-set",{members:members,etag:r.etag||""});
  });
}
/* ---- the live bits ---------------------------------------------------------- */
/* The operator's intent first (#898): what they asked of the member — on
   duty, stopping, stopped, paused, off duty — then what it is doing. */
/* The console's word for a member the operator holds, upper-case (#898). */
function heldWord(u){return String(intentWord(u)==="on duty"?"held":intentWord(u)).toUpperCase();}
function intentWord(u){
  if(!u||!u.intent||u.intent==="on-duty")return "on duty";
  if(u.intent==="off-duty")return u.stopping?"going off duty":"off duty";
  if(u.intent==="stopped"&&u.stopping)return "stopping";
  return u.intent;
}
function liveState(u){
  if(!u)return '<span class="mst">no box yet</span>';
  var st=u.state||"unknown",held=u.intent&&u.intent!=="on-duty";
  return '<span class="mst'+(held?' i-'+esc(u.intent):'')+'">'+esc(intentWord(u))+'</span> '
    +'<span class="mst s-'+esc(st)+'">'+esc(st)+'</span>'+(u.paused&&!held?' <span class="mst s-paused">paused</span>':'')
    +' <span class="rosst">'+esc(rosterStanding(u))+(u.note?' · '+esc(u.note):'')+'</span>';
}
/* The pool entries assigned to BOX that its box does not hold yet: never
   delivered, or owing the current value after a rotate (#780). */
function poolPending(box){
  return (POOL.entries||[]).filter(function(e){
    return (e.members||[]).some(function(m){return m.box===box&&(!m.verdict||m.owes);});
  }).map(function(e){return e.id;});
}
function liveCreds(u,agent,box){
  if(!u)return '<span class="rosst">logins: no box yet</span>';
  /* Asleep (#875): the host tick stopped it, so nothing can be asked of it —
     its logins are read at its next wake, and that is said, not "unknown".
     "unknown" stays a running box whose probe did not answer. */
  if(u.state==="asleep"){
    var pend=poolPending(box||u.box);
    return '<span class="mcred zz">gh: asleep — read at its next wake</span> '
      +'<span class="mcred zz">'+esc(agent||"agent")+': asleep — read at its next wake</span>'
      +(pend.length?' <span class="rosst">assigned: '+esc(pend.join(", "))+', delivered at its next wake</span>':'');
  }
  var ok=function(v){return /flowing|ok/.test(v||"");};
  /* the pill's colour by its word: flowing, then stale and waiting apart from
     unknown or missing, so a slow probe is not painted as a lost login */
  var cls=function(v){v=v||"";return ok(v)?' ok':/stale/.test(v)?' st-stale':/waiting/.test(v)?' st-wait':'';};
  return '<span class="mcred'+cls(u.gh)+'">gh: '+esc(u.gh||"unknown")+'</span> '
    +'<span class="mcred'+cls(u.vendor)+'">'+esc(agent||"agent")+': '+esc(u.vendor||"unknown")+'</span>';
}
function liveHTML(what,box,agent){
  var u=unitOf(box);
  if(what==="state")return liveState(u);
  if(what==="creds")return liveCreds(u,agent,box);
  if(what==="next")return rosterJobButtons({box:box},u,true);
  if(what==="pause")return (u&&(u.intent==="paused"||u.paused))?"▶ Resume":"⏸ Pause";
  if(what==="health")return "";
  return "";
}
/* ---- Health stats (#899) -----------------------------------------------------
   A member's last 24 hours by status, from /api/health: one bar per status,
   its length the share of the time the store covers, animating to the new
   length on every poll; under it a 24-hour strip of when. Eight families,
   the reference palette's dark slots in their fixed order (validated on this
   surface); every bar is labelled and every strip segment says what it was
   on hover, so no status is told by colour alone. */
var HEALTH_FAM=[
  {k:"idle",label:"idle",c:"#338ced",of:["idle"]},
  {k:"limited",label:"limited / held back",c:"#e76624",of:["limited","suppressed"]},
  {k:"asleep",label:"asleep",c:"#00a888",of:["asleep"]},
  {k:"held",label:"held by operator",c:"#d28e05",of:["held"]},
  {k:"waiting",label:"waiting on a human",c:"#e24d8b",of:["waiting"]},
  {k:"working",label:"working",c:"#0aac23",of:["working"]},
  {k:"dark",label:"silent / offline",c:"#9887ef",of:["silent","offline"]},
  {k:"blocked",label:"stuck / auth blocked",c:"#eb6263",of:["stuck","auth"]}];
function healthFam(st){for(var i=0;i<HEALTH_FAM.length;i++)if(HEALTH_FAM[i].of.indexOf(st)>=0)return HEALTH_FAM[i];return HEALTH_FAM[6];}
function healthDur(s){s=Math.round(s);var h=Math.floor(s/3600),m=Math.round((s%3600)/60);return h?h+"h "+(m<10?"0":"")+m+"m":(m?m+"m":s+"s");}
var HEALTH_SEEN={};
function renderHealth(el,h){
  var cov=h.covered_s||0,tot={};
  Object.keys(h.totals||{}).forEach(function(st){var f=healthFam(st);tot[f.k]=(tot[f.k]||0)+h.totals[st];});
  var first=!el.querySelector(".hlth");
  if(first){
    el.innerHTML='<div class="hxtiles four htiles"></div><div class="hlth">'+HEALTH_FAM.map(function(f){
      return '<span class="hl" data-f="'+f.k+'"><i style="background:'+f.c+'"></i>'+esc(f.label)+'</span>'
        +'<span class="hb" data-f="'+f.k+'"><i style="background:'+f.c+'"></i></span><span class="hv" data-f="'+f.k+'"></span>';
    }).join('')+'</div><div class="hstrip" role="img"></div><div class="haxis"><span>24h ago</span><span>12h</span><span>now</span></div>'
      +'<div class="rosst hcov"></div>';
  }
  HEALTH_FAM.forEach(function(f){
    var sec=tot[f.k]||0,pct=cov?100*sec/cov:0;
    var bar=el.querySelector('.hb[data-f="'+f.k+'"] i'),val=el.querySelector('.hv[data-f="'+f.k+'"]');
    /* Bars grow from zero the first time, then move to their new length. */
    if(first){bar.style.width="0";void bar.offsetWidth;}
    bar.style.width=pct.toFixed(2)+"%";
    val.textContent=sec?healthDur(sec)+" · "+Math.round(pct)+"%":"—";
    [].forEach.call(el.querySelectorAll('[data-f="'+f.k+'"]'),function(x){if(!x.classList.contains("hb"))x.classList.toggle("dim",!sec);});
  });
  /* the day in four numbers (#934): of the time the floor saw it */
  var pc=function(k){return cov?Math.round(100*(tot[k]||0)/cov):null;},dark=(tot.dark||0)+(tot.blocked||0);
  var tl=el.querySelector(".htiles");
  if(tl)tl.innerHTML=prTile("Working",pc("working")==null?"—":pc("working")+'<small>%</small>',(tot.working?'<b>'+healthDur(tot.working)+'</b>':'none')+' of it')
    +prTile("Reachable",cov?Math.round(100*(1-dark/cov))+'<small>%</small>':"—",dark?'<b>'+healthDur(dark)+'</b> dark':'never dark',dark?"warm":"")
    +prTile("Held back",pc("limited")==null?"—":pc("limited")+'<small>%</small>','limited',tot.limited?"warm":"")
    +prTile("Seen for",cov?healthDur(cov):"—",'of the last <b>24h</b>');
  var w=h.window_s||86400,strip=el.querySelector(".hstrip");
  strip.innerHTML=(h.segments||[]).map(function(sg){
    var f=healthFam(sg[2]);
    return '<i data-s="'+esc(sg[2])+'" data-a="'+sg[0]+'" data-b="'+sg[1]+'" style="left:'+(100*sg[0]/w).toFixed(3)+'%;width:'+(100*(sg[1]-sg[0])/w).toFixed(3)+'%;background:'+f.c+'"></i>';
  }).join('');
  strip.setAttribute("aria-label",HEALTH_FAM.filter(function(f){return tot[f.k];}).map(function(f){return f.label+" "+healthDur(tot[f.k]);}).join(", ")||"no history yet");
  el.querySelector(".hcov").textContent=cov?("covers "+healthDur(cov)+" of the last 24h — the floor records a member's status on every poll"):"no history yet — the floor records a member's status on every poll";
}
function healthTip(e){
  var t=document.getElementById("htip"),seg=e.target.closest&&e.target.closest(".hstrip i");
  if(!seg){if(t)t.remove();return;}
  if(!t){t=document.createElement("div");t.id="htip";t.className="htip";document.body.appendChild(t);}
  var ago=function(o){return healthDur(86400-o)+" ago";},a=+seg.dataset.a,b=+seg.dataset.b;
  t.textContent=seg.dataset.s+" · "+healthDur(b-a)+" · "+ago(a)+(b>=86399?" → now":" → "+ago(b));
  t.style.left=Math.min(window.innerWidth-t.offsetWidth-8,e.clientX+12)+"px";t.style.top=(e.clientY-34)+"px";
}
document.addEventListener("mousemove",healthTip);
function loadHealth(){
  [].forEach.call(document.querySelectorAll("#pagebody [data-health]"),function(el){
    var box=el.dataset.health;
    if(HEALTH_SEEN[box]&&Date.now()-HEALTH_SEEN[box]<15000&&el.querySelector(".hlth"))return;
    HEALTH_SEEN[box]=Date.now();
    api("/api/health?box="+encodeURIComponent(box)).then(function(h){if(h&&!h.error&&el.isConnected)renderHealth(el,h);})
      .catch(function(){if(el.isConnected&&!el.querySelector(".hlth"))el.innerHTML='<div class="rosst">health history unavailable</div>';});
  });
}
function pageOnPoll(){
  msgPoll();
  if(PAGE.waiting&&LIVE)return pageRoute();
  if(!PAGE.route)return;
  [].forEach.call(document.querySelectorAll("#pagebody [data-live]"),function(el){
    var h=liveHTML(el.dataset.live,el.dataset.box,el.dataset.agent);
    if(el.innerHTML!==h)el.innerHTML=h;
  });
  if(LIVE)loadHealth();
  applyBusy();
}
function live(what,box,agent){
  return '<span data-live="'+what+'" data-box="'+esc(box)+'"'+(agent?' data-agent="'+esc(agent)+'"':'')+'>'+liveHTML(what,box,agent)+'</span>';
}
/* ---- summaries for the fleet's pages, in the Host tab's system (#934) ---- */
function hxCrewSum(members){
  var fams={},agents={},roles={},look=0,n=members.length;
  members.forEach(function(m){var u=unitOf(m.box),f=u?healthFam(fleetState(u)):null,k=f?f.k:"none";
    fams[k]=(fams[k]||0)+1;agents[m.agent]=(agents[m.agent]||0)+1;
    String(m.room||"").split(",").filter(Boolean).forEach(function(x){roles[x]=(roles[x]||0)+1;});
    if(f&&(f.k==="blocked"||f.k==="dark"||f.k==="limited"))look++;});
  var parts=HEALTH_FAM.map(function(f){return {name:f.label,v:fams[f.k]||0,col:f.c};}).filter(function(p){return p.v;});
  if(fams.none)parts.push({name:"no box yet",v:fams.none,col:"#2a3a4c"});
  var cnt=function(v){return String(v);};
  var list=function(o){return Object.keys(o).sort(function(a,b){return o[b]-o[a];}).map(function(k){return {name:k,v:o[k],note:Math.round(o[k]/n*100)+'%'};});};
  return hxHead("THE CREW",n+" members · now")
    +'<div class="hxtiles four">'
    +prTile("Working",String(fams.working||0),'of <b>'+n+'</b> members')
    +prTile("Idle or asleep",String((fams.idle||0)+(fams.asleep||0)),'awake with nothing, or stopped')
    +prTile("Needs a look",String(look),'limited, stuck, silent or offline',look?"warm":"")
    +prTile("Held",String((fams.held||0)+(fams.waiting||0)),'by the operator, or on a person')
    +'</div>'
    +'<div class="prch"><div class="prct">BY STATE <span>every member, as the floor reads it now</span></div>'+hxSeg(parts,cnt)+hxLegend(parts,cnt)+'</div>'
    +'<div class="prrow"><div class="prch"><div class="prct">BY AGENT</div>'+hxBars(list(agents),cnt)+'</div>'
    +'<div class="prch"><div class="prct">BY ROLE</div>'+hxBars(list(roles),cnt)+'</div></div>';}
function hxCredSum(members){
  var st={ok:0,stale:0,waiting:0,bad:0,asleep:0},n=0;
  members.forEach(function(m){var u=unitOf(m.box);
    [u&&u.gh,u&&u.vendor].forEach(function(v){n++;v=String(v||"unknown");
      if(u&&u.state==="asleep")st.asleep++;else if(/flowing|ok/.test(v))st.ok++;else if(/stale/.test(v))st.stale++;else if(/waiting/.test(v))st.waiting++;else st.bad++;});});
  var parts=[{name:"flowing",v:st.ok,col:"#0aac23"},{name:"asleep",v:st.asleep,col:"#00a888"},{name:"waiting",v:st.waiting,col:"#d28e05"},{name:"stale",v:st.stale,col:"#e76624"},{name:"unknown or missing",v:st.bad,col:"#eb6263"}].filter(function(p){return p.v;});
  var cnt=function(v){return String(v);};
  return hxHead("LOGINS AT A GLANCE",members.length+" members · a GitHub and an agent login each")
    +'<div class="hxtiles four">'
    +prTile("Flowing",String(st.ok),'of <b>'+n+'</b> logins')
    +prTile("Stale",String(st.stale),'read, but old',st.stale?"warm":"")
    +prTile("Waiting",String(st.waiting),'for a valid probe')
    +prTile("Unknown or missing",String(st.bad),'the box did not answer, or no login',st.bad?"hot":"")
    +'</div>'+hxSeg(parts,cnt)+hxLegend(parts,cnt);}
function hxRepoSum(r,eng){
  var work=(r.fleet.work||r.fleet[REGKINDS[0][0]]||{entries:[]}).entries||[],all={},owners={};
  REGKINDS.forEach(function(k){((r.fleet[k[0]]||{}).entries||[]).forEach(function(e){all[e]=1;owners[e.split("/")[0]]=1;});});
  var ok=(eng.owners||[]).filter(function(o){return o.ok;}).length,narrow=Object.keys(r.boxes||{}).filter(function(b){return REGKINDS.some(function(k){return r.boxes[b][k[0]]&&!r.boxes[b][k[0]].inherited;});}).length;
  return hxHead("AT A GLANCE")
    +'<div class="hxtiles four">'
    +prTile("Repositories",String(Object.keys(all).length),'across <b>'+Object.keys(owners).length+'</b> owners')
    +prTile("Worked on",String(work.length),'in the work registry')
    +prTile("Engine reads",eng.configured?String(ok)+'<small> of '+(eng.owners||[]).length+'</small>':'—',eng.configured?'owners the App is on':'no GitHub App',eng.configured?"":"warm")
    +prTile("Narrowed",String(narrow),'members with their own scope')
    +'</div>'
    +(eng.configured?'':'<div class="hxalert warn"><span class="hxtag warn">▲ no GitHub App</span>The host has no engine App, so the tick reads these boards with the host\'s own gh login, if it has one. <a href="#/credentials">Credentials</a> sets one up.</div>');}
/* ---- #/members --------------------------------------------------------------- */
function defaultName(agent,roles){return (agent||"agent")+"-"+(roles[0]||"member");}
/* The world's host level (#932): no single roster, so every fleet's crew, a
   block per fleet with its members and their state, each opening that
   building's own Crew (or Repos) window, where members are added and edited.
   Read from the world's own state, so it answers in the demo as in LIVE. */
function renderWorldFleets(what){
  var W=window.FLEETWORLD,fl=(W&&W.fleets&&W.fleets())||[],crew=what==="members";
  var ch=fl.filter(function(f){return f.chair;}),pr=fl.filter(function(f){return !f.chair;}),n=0;
  pr.forEach(function(f){n+=f.units.length;});
  var CHW={planner:"Planner HQ",sentinel:"Sentinel Watch",mechanic:"Mechanic Shop"};
  var block=function(f){
    var u=f.units,on=u.filter(function(x){return fleetState(x)==="working";}).length;
    return '<div class="pgsec wfl" style="--fc:'+esc(f.col||"#5fd6ff")+'"><div class="wflh"><b>'+esc(f.chair?CHW[f.chair]||f.id:f.id)+'</b>'
      +'<span class="rosst">'+(f.chair?esc(f.chair)+' chair · ':'')+u.length+' member'+(u.length===1?'':'s')+(u.length?' · '+on+' working':'')+(f.placed?'':' · not on the map')+'</span>'
      +'<button class="lbtn" data-wfl="'+esc(f.id)+'" data-wtab="'+(crew?"members":"repositories")+'"'+(f.placed?'':' disabled title="place its building first (the builder, B)"')+'>Open '+(crew?'its Crew':'its Repos')+' →</button></div>'
      +(crew?(u.length?'<div class="wflm">'+u.map(function(x){var fm=healthFam(fleetState(x));
        return '<a class="wflu" href="#/m/'+encodeURIComponent(UNITID(x))+'" style="--st:'+fm.c+'"><i style="color:'+ROLECOL(x)+'">'+ROLEGLYPH(x)+'</i><b>'+esc(UNITID(x))+'</b><span>'+esc(fleetState(x))+'</span></a>';}).join('')+'</div>'
        :'<div class="regnote">'+(f.chair?'Nobody in the chair: train one from its building.':'No member yet: open its Crew to add the first.')+'</div>'):'')+'</div>';};
  var h='<div class="pgtitle">'+(crew?'Every crew':'Every fleet\'s repositories')+' <span class="rosst">'+pr.length+' fleet'+(pr.length===1?'':'s')+(crew?' · '+n+' member'+(n===1?'':'s'):'')+'</span></div>'
    +'<div class="regnote">'+(crew?'The host\'s fleets, each a building. A fleet\'s own Crew adds, edits and retires its members.':'Each fleet works its own repositories: open a fleet to read and change them.')+'</div>'
    +(fl.length?pr.map(block).join('')+(crew?ch.map(block).join(''):''):'<div class="regnote">No fleet on this host yet: <b>B</b> opens the builder.</div>');
  document.getElementById("pagebody").innerHTML=h;
  return Promise.resolve();
}
document.addEventListener("click",function(e){var b=e.target.closest&&e.target.closest("[data-wfl]");if(!b)return;
  var W=window.FLEETWORLD;if(W&&W.openFleet)W.openFleet(b.dataset.wfl,b.dataset.wtab);});
function renderMembers(){
  if(WORLDPAGE&&!FLEET_ID)return renderWorldFleets("members");
  return Promise.all([api("/api/roster"),api("/api/pool").catch(function(){return null;})]).then(function(rs){
    var r=rs[0];
    if(rs[1]&&rs[1].entries)POOL=rs[1];
    if(!r||!r.members)throw new Error("could not read the roster");
    if(PAGE.route!=="members")return;
    ROSTER_OPTS={agents:r.agents||[],roles:r.roles||[],models:r.models||{},etag:r.etag||""};
    var a0=ROSTER_OPTS.agents[0]||"",r0=ROSTER_OPTS.roles[0]?[ROSTER_OPTS.roles[0]]:[];
    var h='<div class="pgtitle">Members <span class="rosst">'+r.members.length+' · '+esc(r.path||"")+'</span></div>'
      +'<div class="pgbar"><button class="lbtn" data-pg="add-open">＋ Add member</button></div>'
      +'<div class="pgsec mform" id="addform" hidden>'
      +'<div class="mfrow"><label>agent<select class="rosin" data-k="add-agent">'+ROSTER_OPTS.agents.map(function(a){return '<option>'+esc(a)+'</option>';}).join('')+'</select></label>'
      +'<label>name<input class="rosin" data-k="add-name" spellcheck="false" placeholder="'+esc(defaultName(a0,r0))+'"></label></div>'
      +'<div class="mfrow"><span class="mflab">roles</span><div class="regsel rossel" data-k="add-roles">'+ROSTER_OPTS.roles.map(function(x,i){return '<label class="regopt"><input type="checkbox" value="'+esc(x)+'"'+(i===0?' checked':'')+'><span>'+esc(x)+'</span></label>';}).join('')+'</div></div>'
      +'<div class="mfrow"><label>model <span class="mfmodel" data-k="add-model-wrap">'+modelSelect("add-model",a0,"")+'</span></label></div>'
      +'<div class="mfrow"><label>mint from <span class="rosst">optional: a box or box/snapshot</span><input class="rosin" data-k="add-from" spellcheck="false" placeholder="(blank mint)"></label></div>'
      +'<div class="regnote">Adding writes the line to <code>fleet.roster</code> and nothing else. The member\'s page then offers its next step: <b>Create</b> mints, starts and hires the box.</div>'
      +'<div class="regacts"><button class="lbtn" data-pg="add-save">Add</button><button class="lbtn" data-pg="add-cancel">Cancel</button></div></div>';
    if(!r.members.length)h+='<div class="regnote">No member yet: <b>Add member</b> names the first.</div>';
    else h+='<div class="pgsec prsec" id="crewsum">'+hxCrewSum(r.members)+'</div>';
    h+='<div class="mgrid">'+r.members.map(function(m){
      var mu=unitOf(m.box),mf=mu?healthFam(fleetState(mu)):null;
      return '<div class="mcard" data-box="'+esc(m.box)+'"'+(mf?' style="--st:'+mf.c+'"':'')+'>'
        +'<div class="mhead"><a href="#/member/'+encodeURIComponent(m.box)+'"><b>'+esc(m.box)+'</b></a><span class="rosst">'+esc(m.agent)+(modelLabel(m)?' · '+esc(modelLabel(m)):'')+' · '+esc((m.room||"").split(",").join(", ")||"no role")+'</span></div>'
        +'<div class="mline">'+live("state",m.box)+'</div>'
        +'<div class="mline">'+live("creds",m.box,m.agent)+'</div>'
        +'<div class="mline mnext">'+live("next",m.box)+' <a class="lbtn" href="#/member/'+encodeURIComponent(m.box)+'">Open →</a></div></div>';
    }).join('')+'</div>';
    document.getElementById("pagebody").innerHTML=h;
    applyBusy();
  });
}
function addForm(){return document.getElementById("addform");}
function addRolesChecked(f){return [].map.call(f.querySelectorAll('[data-k="add-roles"] input:checked'),function(i){return i.value;});}
function addNameSync(){
  var f=addForm();if(!f)return;
  var agent=f.querySelector('[data-k="add-agent"]').value;
  f.querySelector('[data-k="add-name"]').placeholder=defaultName(agent,addRolesChecked(f));
  var w=f.querySelector('[data-k="add-model-wrap"]');
  if(w&&w.dataset.agent!==agent){w.dataset.agent=agent;w.innerHTML=modelSelect("add-model",agent,"");}
}
function addSave(){
  var f=addForm();if(!f)return;
  var agent=f.querySelector('[data-k="add-agent"]').value,roles=addRolesChecked(f);
  var name=f.querySelector('[data-k="add-name"]').value.trim()||defaultName(agent,roles);
  var from=f.querySelector('[data-k="add-from"]').value.trim();
  var msel=f.querySelector('[data-k="add-model"]'),model=msel?msel.value:"";
  var acts=f.querySelector(".regacts");
  if(!roles.length){pgSay(acts,{ok:false,error:"pick at least one role"},"");return;}
  var dup=false;
  return rosterWrite(function(members){
    if(members.some(function(m){return m.box===name;})){dup=true;return null;}
    return members.concat([{box:name,agent:agent,roles:roles,from:from,creds:"",model:model}]);
  }).then(function(r){
    if(dup){setStatus("add member: "+name+" is already on the roster",true);pgSay(acts,{ok:false,error:name+" is already on the roster"},"");return;}
    if(r&&r.ok){goto("#/member/"+encodeURIComponent(name));return;}
    pgSay(acts,r,"");
  },function(e){setStatus("add member: "+e.message,true);pgSay(acts,{ok:false,error:e.message},"");});
}
/* ---- #/member/<box> ------------------------------------------------------------ */
function renderMember(box){
  return Promise.all([api("/api/roster"),api("/api/credentials").catch(function(){return null;}),
                      api("/api/pool").catch(function(){return null;}),pollRegistries(),
                      api("/api/host?fresh=1").catch(function(e){return {error:e.message};})]).then(function(rs){
    var r=rs[0];if(!r||!r.members)throw new Error("could not read the roster");
    if(PAGE.route!=="member"||PAGE.box!==box)return;
    ROSTER_OPTS={agents:r.agents||[],roles:r.roles||[],models:r.models||{},etag:r.etag||""};
    CREDS_OPTS={members:(rs[1]&&rs[1].members)||[],agents:(rs[1]&&rs[1].agents)||{}};
    POOL=(rs[2]&&rs[2].entries)?rs[2]:{entries:[],members:[],error:(rs[2]&&rs[2].error)||"the pool could not be read"};
    var regs=rs[3],m=r.members.filter(function(x){return x.box===box;})[0];
    if(rs[4]&&rs[4].presets)SIZE_PRESETS=rs[4].presets;
    var body=document.getElementById("pagebody");
    if(!m){
      body.innerHTML='<div class="pgtitle"><a href="#/members">← Members</a> · '+esc(box)+'</div>'
        +'<div class="regnote"><b>'+esc(box)+'</b> is not on this fleet\'s roster. <a href="#/members">Members</a> lists who is.</div>';
      return;
    }
    var u=unitOf(box),cm=CREDS_OPTS.members.filter(function(x){return x.box===box;})[0]||{box:box,agent:m.agent,services:{gh:["token"],agent:(CREDS_OPTS.agents[m.agent]||[])}};
    var written=(m.room||"").split(",").filter(Boolean),chosen={};written.forEach(function(x){chosen[x]=1;});
    var kept=written.filter(function(x){return ROSTER_OPTS.roles.indexOf(x)<0;});
    var hired=!!(u&&u.hired==="yes"),agentKinds=credsKinds(cm,"agent");
    var h='<div class="pgtitle"><a href="#/members">← Members</a> · <b>'+esc(box)+'</b> <span class="rosst">'+esc(m.agent)+(modelLabel(m)?' · '+esc(modelLabel(m)):'')+' · '+esc(written.join(", ")||"no role")+'</span></div>'
      +'<div class="pgsec" data-tab="settings"><div class="wt"><span class="dot"></span>LIFECYCLE</div>'
      +'<div class="mline">'+live("state",box)+'</div>'
      +'<div class="pgbar">'+live("next",box)
      +'<button class="lbtn" data-act="power-on" data-scope="box:'+esc(box)+'" data-tip="crew start '+esc(box)+' — lifts a stop; the box comes up on duty">▶ Start</button>'
      +'<button class="lbtn" data-act="power-off" data-scope="box:'+esc(box)+'" data-tip="crew stop '+esc(box)+' — held off, keeping its claims, until Start">■ Stop</button>'
      +'<button class="lbtn" data-act="restart" data-scope="box:'+esc(box)+'">↻ Restart</button>'
      +'<button class="lbtn" data-act="pause" data-act-also="resume" data-scope="box:'+esc(box)+'" data-tip="Pause freezes it exactly where it is; Resume continues the same session, however long from now">'+live("pause",box)+'</button>'
      +'<button class="lbtn" data-act="unhire" data-scope="box:'+esc(box)+'" data-tip="crew unhire '+esc(box)+' — off duty: claims back to the board, box stopped and kept">⏏ Unhire</button>'
      +'<button class="lbtn" data-pg="logs">▤ Logs</button></div>'
      +'<div class="regnote"><b>Stop</b> holds it off, keeping its claims: it finishes its run (or, forced, ends it now), and the host tick never starts it until <b>Start</b>. <b>Pause</b> freezes it where it is; <b>Resume</b> continues the same session, however long from now. <b>Unhire</b> hands its claims back and stops it; <b>Hire</b> puts it back. <b>Create</b> mints, starts and hires the box (its plan is shown first); <b>Upgrade</b> re-installs this host\'s engine on it. One job runs at a time on the host.</div></div>'
      +'<div class="pgsec" data-tab="health"><div class="wt"><span class="dot"></span>HEALTH <span class="rosst">the last 24 hours</span></div>'
      +'<div class="hpanel" data-health="'+esc(box)+'"><div class="rosst">reading…</div></div></div>'
      +'<div class="pgsec" id="sizesec" data-tab="size"><div class="wt"><span class="dot"></span>SIZE <span class="rosst">its box\'s cpu, memory and disk</span></div>'
      +sizeSection(box,rs[4])+'</div>'
      +'<div class="pgsec" data-tab="logins"><div class="wt"><span class="dot"></span>LOGINS <span class="rosst">set here, never read back</span></div>'
      +'<div class="mline">'+live("creds",box,m.agent)+'</div>'
      +'<table class="rostbl"><tbody><tr class="credrow" data-box="'+esc(box)+'"><td>'
      +'<select class="rosin" data-k="service"><option value="gh">gh</option>'+(agentKinds.length?'<option value="agent"'+(hired?'':' disabled title="hire it first — the agent credential is set against the profile hire installs"')+'>'+esc(m.agent)+(hired?'':' (after hire)')+'</option>':'')+'</select>'
      +'<select class="rosin" data-k="kind">'+credsKindOptions(cm,"gh")+'</select></td>'
      +'<td><input class="rosin" data-k="secret" type="password" autocomplete="new-password" spellcheck="false" placeholder="paste — never shown again">'
      +'<div class="rosst credverdict"></div></td><td><button class="lbtn" data-cred="set">Set</button></td></tr></tbody></table>'
      +'<div class="regnote">The value goes to the box once, as the input of the same shell the CLI\'s login verb runs, lands where its CLI reads it (0600), and is never shown, logged or kept on the host. The box must be running.</div>'
      +'<div class="wt" style="margin-top:8px">FROM THE POOL</div>'
      +'<table class="rostbl"><tbody><tr data-box="'+esc(box)+'">'+poolAssignCell(m)+'</tr></tbody></table>'
      +'<div class="regnote">Pool entries are added on <a href="#/credentials">Credentials</a>.</div></div>'
      +'<div class="pgsec" data-tab="scope"><div class="wt"><span class="dot"></span>SCOPE <span class="rosst">the fleet\'s repositories this member watches</span></div>'
      +memberScope(box,regs)+'</div>'
      +'<div class="pgsec" data-tab="settings"><div class="wt"><span class="dot"></span>EDIT</div>'
      +'<div class="mfrow"><span class="mflab">roles</span><div class="regsel rossel" data-k="ed-roles" data-written="'+esc(written.join(","))+'">'+ROSTER_OPTS.roles.map(function(x){return '<label class="regopt"><input type="checkbox" value="'+esc(x)+'"'+(chosen[x]?' checked':'')+'><span>'+esc(x)+'</span></label>';}).join('')+'</div></div>'
      +(kept.length?'<div class="rosst">'+esc(kept.join(","))+' · kept as written, not editable here</div>':'')
      +'<div class="mfrow"><label>model '+modelSelect("ed-model",m.agent,m.model||"")+'</label></div>'
      +'<div class="mfrow"><label>mint from<input class="rosin" data-k="ed-from" value="'+esc(m.from||"")+'" placeholder="(blank mint)" spellcheck="false"></label></div>'
      +'<div class="regacts"><button class="lbtn" data-pg="ed-save">Save</button><button class="lbtn rosdrop" data-pg="remove">Remove from the roster</button></div>'
      +'<div class="regnote">The model is what its sessions run unless a duty names its own tier; a change reaches a hired member at its next wake, when the host tick re-stages the roster. The name and agent are the box\'s: a different one is a new member. Removing writes the roster only, and only for a member off duty: <b>Unhire</b> it first, which hands its claims back and stops its box (#898). A member never hired is removed as it is.</div></div>';
    body.innerHTML=h;
    applyBusy();
    if(LIVE){HEALTH_SEEN[box]=0;loadHealth();}
  });
}
/* ---- a member's size, and the host's room (#922) ---------------------------- */
function fmtBytes(b){
  if(b==null)return "?";
  var u=["B","KiB","MiB","GiB","TiB"],i=0;
  while(b>=1024&&i<u.length-1){b/=1024;i++;}
  return (Math.round(b*10)/10)+u[i];
}
function sizeText(x){return x?(x.cpu+" cpu / "+x.memory+" / "+x.disk):"?";}
function hostRoom(h){
  if(!h||h.error||!h.host)return '<div class="regnote">the host could not be read'+(h&&h.error?': '+esc(h.error):'')+'</div>';
  var H=h.host,A=h.allotted||{all:{},running:{}},pool=H.pool;
  var memPct=H.memory_bytes?Math.round(100*(A.running.memory_bytes||0)/H.memory_bytes):0;
  return '<div class="hostroom">'
    +'<div class="mline"><b>host</b> '+esc(String(H.cpus))+' cpu · memory '+fmtBytes(H.memory_bytes)+' ('+fmtBytes(H.memory_available_bytes)+' available)'
    +(pool?' · pool '+esc(pool.name)+' '+fmtBytes(pool.total_bytes)+' ('+fmtBytes(pool.used_bytes)+' used)':' · pool: not readable from this account')+'</div>'
    +'<div class="mline"><b>allotted</b>, every box: cpu '+esc(String(A.all.cpu||0))+' of '+esc(String(H.cpus))+' · memory '+fmtBytes(A.all.memory_bytes)+' · disk '+fmtBytes(A.all.disk_bytes)+(pool?' of '+fmtBytes(pool.total_bytes):'')+'</div>'
    +'<div class="mline"><b>running</b>: cpu '+esc(String(A.running.cpu||0))+' · memory '+fmtBytes(A.running.memory_bytes)+' of '+fmtBytes(H.memory_bytes)
    +' <span class="hbar"><i style="width:'+Math.min(memPct,100)+'%;background:'+(memPct>100?'#dc3c3d':memPct>90?'#fbb315':'#338ced')+'"></i></span> '+(memPct>100?'<b class="hxtag crit">● '+(memPct/100).toFixed(1)+'× the host</b>':memPct+'%')+'</div>'
    +'<div class="regnote">Allotted is not used: incus reserves neither a VM\'s memory nor its disk up front, so the sums can pass the host. Memory is the one that kills: a host out of it OOM-kills a box.</div></div>';
}
function sizeSection(box,h){
  if(!h||h.error||!h.boxes)return hostRoom(h);
  var b=h.boxes.filter(function(x){return x.box===box;})[0]||null,w=b&&b.want,P=h.presets||{};
  var running=!!(b&&b.state==="running");
  var cur=w||{cpu:"",memory:"",disk:""};
  /* The option the line names today: its preset, the role's default, or custom. */
  var picked="custom";
  if(w&&w.source!=="line")picked="default";
  else if(w)["s","m","l","xl"].forEach(function(k){var p=P[k];if(p&&p.cpu===w.cpu&&p.memory===w.memory&&p.disk===w.disk)picked=k;});
  var opt=function(k,title,fig){
    return '<label class="szopt"><input type="radio" name="szp" value="'+k+'"'+(k===picked?' checked':'')+'>'
      +'<b>'+esc(title)+'</b><span>'+esc(fig)+'</span></label>';
  };
  var opts=["s","m","l","xl"].map(function(k){var p=P[k];return opt(k,k,p?p.cpu+" cpu · "+p.memory+" · "+p.disk:"");}).join('')
    +opt("custom","custom","your own figures")+opt("default","role default","its role conf's");
  return '<div class="szline">'+(b?'carries <b>'+esc(sizeText(b))+'</b> · '+esc(b.state):'no box yet')
    +' · its line asks <b>'+esc(sizeText(w))+'</b>'+(w&&w.source!=="line"?' (the role\'s default)':'')
    +(b&&b.pending?' · <b class="pend">PENDING — applies at its next restart</b>':'')+'</div>'
    +'<div class="szpick" data-k="sz-preset">'+opts+'</div>'
    +'<div class="szcustom" data-k="sz-custom"><label>cpu<input class="rosin" data-k="sz-cpu" value="'+esc(String(cur.cpu||""))+'" spellcheck="false"></label>'
    +'<label>memory<input class="rosin" data-k="sz-memory" value="'+esc(cur.memory||"")+'" spellcheck="false" placeholder="12GiB"></label>'
    +'<label>disk<input class="rosin" data-k="sz-disk" value="'+esc(cur.disk||"")+'" spellcheck="false" placeholder="80GiB"></label></div>'
    +(running?'<label class="szrestart"><input type="checkbox" data-k="sz-restart"><span>restart it now to apply: graceful, its duty run ends first</span></label>':'')
    +'<div class="regacts"><button class="lbtn" data-pg="size-plan">Show the plan</button></div>'
    +'<div class="regnote">The size is its roster line\'s (<code>size=</code>). A stopped box takes it at once; a running one at its next restart, or now with the restart ticked. A disk only grows: for a smaller box, mint a smaller box.</div>'
    +hostRoom(h);
}
/* Picking a preset shows its figures in the custom fields; typing a figure
   picks custom (#922). */
function onSizeChange(t){
  var sec=document.getElementById("sizesec");if(!sec||!sec.contains(t))return false;
  if(t.name==="szp"){
    var p=SIZE_PRESETS[t.value];
    if(p){sec.querySelector('[data-k="sz-cpu"]').value=p.cpu;sec.querySelector('[data-k="sz-memory"]').value=p.memory;sec.querySelector('[data-k="sz-disk"]').value=p.disk;}
    return true;
  }
  if(/^sz-(cpu|memory|disk)$/.test(t.dataset.k||"")){var c=sec.querySelector('input[name="szp"][value="custom"]');if(c)c.checked=true;return true;}
  return false;
}
var SIZE_PRESETS={};
/* The request the SIZE section's choice makes (#922): a preset or the role's
   default, or the custom figures that differ from what the line asks. */
function sizeRequest(box){
  var sec=document.getElementById("sizesec");if(!sec)return null;
  var pick=sec.querySelector('input[name="szp"]:checked'),v=pick?pick.value:"custom";
  var body={verb:"resize",box:box,plan:true};
  if(v!=="custom")body.size=v;
  else["cpu","memory","disk"].forEach(function(k){var i=sec.querySelector('[data-k="sz-'+k+'"]');if(i&&i.value.trim())body[k]=i.value.trim();});
  var rs=sec.querySelector('[data-k="sz-restart"]');if(rs&&rs.checked)body.restart=true;
  return body;
}
function memberScope(box,regs){
  if(!regs||!regs.boxes||!regs.boxes[box])return '<div class="regnote">the registries could not be read for '+esc(box)+'</div>';
  return REGKINDS.map(function(k){
    var kind=k[0],cell=regs.boxes[box][kind],fleet=regs.fleet[kind];
    var head='<div class="regblk" data-kind="'+kind+'"><div class="wt">'+k[1]
      +'<span class="regsrc '+(cell.inherited?"inherit":"override")+'">'+(cell.inherited?"inherited":"selected")+'</span></div>';
    if(!fleet.entries.length)return head+'<div class="regempty">the fleet\'s list names no repositories — there is nothing to select. <a href="#/repositories">Repositories</a> adds them.</div></div>';
    var on={};cell.entries.forEach(function(e){on[e]=1;});
    return head+'<div class="regsel">'+fleet.entries.map(function(e){
        return '<label class="regopt"><input type="checkbox" value="'+esc(e)+'"'+(on[e]?' checked':'')+'><span>'+esc(e)+'</span></label>';
      }).join('')+'</div>'
      +'<div class="regacts"><button class="lbtn" data-pg="scope-save">Save selection</button>'
      +'<button class="lbtn" data-pg="scope-inherit"'+(cell.inherited?' style="opacity:.5"':'')+'>Inherit the fleet\'s list</button></div></div>';
  }).join('');
}
/* ---- #/repositories ------------------------------------------------------------ */
function renderRepositories(){
  if(WORLDPAGE&&!FLEET_ID)return renderWorldFleets("repositories");
  return Promise.all([pollRegistries(),api("/api/engine").catch(function(){return null;}),api("/api/panel").catch(function(){return null;})]).then(function(rs){
    var r=rs[0],eng=rs[1]||{},pan=rs[2];
    if(!r||!r.fleet)throw new Error("could not read the registries");
    if(PAGE.route!=="repositories")return;
    PAGE.data=r;
    var owners={};(eng.owners||[]).forEach(function(o){owners[String(o.owner).toLowerCase()]=o;});
    var reach=function(repo){
      if(!eng.configured)return '';   /* said once, above the lists */
      var o=owners[repo.split("/")[0].toLowerCase()];
      if(!o)return '<span class="rosst">engine: not read yet</span>';
      return o.ok?'<span class="mcred ok">engine ✓</span>':'<span class="mcred" title="'+esc(o.error)+'">engine ✗ not installed on '+esc(o.owner)+'</span>';
    };
    var h='<div class="pgtitle">Repositories <span class="rosst">this fleet\'s — '+esc(r.config_dir||"")+'</span></div>'
      +'<div class="regnote">What this fleet works on. Each fleet has its own lists; only the engine\'s GitHub App is the host\'s (<a href="#/credentials">Credentials</a>). A member can narrow its scope to some of them on its own page. A change reaches each member at its next wake, when the host tick re-stages it.</div>';
    h+='<div class="pgsec prsec" id="reposum">'+hxRepoSum(r,eng)+'</div>';
    h+=REGKINDS.map(function(k){
      var kind=k[0],f=r.fleet[kind],note="";
      if(f.present===false&&f.served_from){
        note='<div class="regnote">'+esc(f.path)+' does not exist in this fleet definition. The '+f.entries.length+' entr'+(f.entries.length===1?"y":"ies")+' below come from the shipped '+esc(f.served_from)+', which is what the CLI stages to a box too. Saving writes the definition\'s own file, and it wins from then on.</div>';
      }
      var narrow=Object.keys(r.boxes||{}).filter(function(b){return !r.boxes[b][kind].inherited;});
      return '<div class="pgsec regblk" data-kind="'+kind+'"><div class="wt"><span class="dot"></span>'+k[1]+'</div>'
        +'<div class="regpath" title="'+esc(k[2])+'">'+esc(f.path)+'</div>'+note
        +(f.entries.length?f.entries.map(function(e){
            return '<div class="reporow"><span class="repo">'+esc(e)+'</span>'+reach(e)
              +'<button class="lbtn rosdrop" data-pg="repo-rm" data-repo="'+esc(e)+'" title="remove from this fleet\'s list">✕</button></div>';
          }).join(''):'<div class="regempty">no repository yet</div>')
        +'<div class="reporow"><input class="rosin" data-k="repo-new" spellcheck="false" placeholder="owner/repo"><button class="lbtn" data-pg="repo-add">Add</button></div>'
        +(narrow.length?'<div class="rosst">narrowed by: '+narrow.map(function(b){return '<a href="#/member/'+encodeURIComponent(b)+'">'+esc(b)+'</a>';}).join(", ")+'</div>':'')
        +'</div>';
    }).join('');
    h+=panelSection(pan);
    document.getElementById("pagebody").innerHTML=h;
  });
}
/* The fleet's review panel and triage actor (#879): crew's own setting, which
   wins over a repository's .github/labels.conf. The page suggests what this
   fleet's reviewers answer as, flags a reviewer off the panel, and names a
   member still staged with an older panel — the setting reaches a box only at
   its next wake — the host tick re-stages it then (#886) — or Upgrade. */
function panelSection(p){
  var h='<div class="pgsec" id="panelsec"><div class="wt"><span class="dot"></span>REVIEW PANEL <span class="rosst">this fleet\'s — wins over each repository\'s labels.conf</span></div>';
  if(!p)return h+'<div class="regempty">the panel could not be read</div></div>';
  h+='<div class="regnote">Who this fleet\'s builders ask for reviews, on every repository above, and the triage actor (which never reviews). Empty: each repository\'s own <code>.github/labels.conf</code> decides. A change reaches each member at its next wake (the host tick re-stages it), or at once with <b>Upgrade</b>.</div>';
  (p.flags||[]).forEach(function(f){h+='<div class="rosst bad">⚠ '+esc(f)+'</div>';});
  if((p.stale||[]).length)h+='<div class="rosst bad">staged with an older panel — they get the new one at their next wake, or Upgrade them now: '+p.stale.map(function(b){return '<a href="#/member/'+encodeURIComponent(b)+'">'+esc(b)+'</a>';}).join(", ")+'</div>';
  var sb=(p.suggest&&p.suggest.bench)||[],st=(p.suggest&&p.suggest.triage)||"";
  var differs=sb.length&&sb.join(" ")!==(p.bench||[]).join(" ");
  h+='<div class="reporow">panel <input class="rosin" data-k="panel-bench" spellcheck="false" placeholder="(empty: the repositories decide)" value="'+esc((p.bench||[]).join(" "))+'" style="width:22em"></div>'
    +'<div class="reporow">triage actor <input class="rosin" data-k="panel-triage" spellcheck="false" placeholder="(none)" value="'+esc(p.triage||"")+'" style="width:12em"></div>'
    +(differs||(st&&st!==p.triage)?'<div class="rosst">your members answer as: reviewers <b>'+esc(sb.join(" ")||"—")+'</b>, triage <b>'+esc(st||"—")+'</b> <button class="lbtn" data-pg="panel-suggest" data-bench="'+esc(sb.join(" "))+'" data-triage="'+esc(st)+'">Use these</button></div>':'')
    +'<div class="regacts"><button class="lbtn" data-pg="panel-save">Save panel</button></div></div>';
  return h;
}
function repoWrite(kind,entries,scope,okText){
  return act("ov:reg","registry-set",{kind:kind,entries:entries}).then(function(r){
    return pgAfter(r,scope,'#pagebody .regblk[data-kind="'+kind+'"]',okText);});
}
/* ---- #/credentials ------------------------------------------------------------- */
function renderCredentials(){
  return Promise.all([api("/api/credentials"),api("/api/pool").catch(function(){return null;}),api("/api/engine").catch(function(){return null;})]).then(function(rs){
    var r=rs[0];if(!r||!r.members)throw new Error("could not read the credential kinds");
    if(PAGE.route!=="credentials")return;
    CREDS_OPTS={members:r.members,agents:r.agents||{}};
    POOL=(rs[1]&&rs[1].entries)?rs[1]:{entries:[],members:[],error:(rs[1]&&rs[1].error)||"the pool could not be read"};
    ENGINE=rs[2]||{configured:false,error:"the engine's App could not be read"};
    var h='<div class="pgtitle">Credentials <span class="rosst">set, never read back</span></div>'
      +'<div class="pgsec" id="engsec"><div class="wt"><span class="dot"></span>ENGINE <span class="rosst">host-wide: every fleet on this host</span></div>'+engineSection()+'</div>'
      +(r.members.length?'<div class="pgsec prsec" id="credsum">'+hxCredSum(r.members)+'</div>':'')
      +'<div class="pgsec"><div class="wt"><span class="dot"></span>MEMBERS\' LOGINS <span class="rosst">each is set on the member\'s own page</span></div>'
      +(r.members.length?'<table class="rostbl"><thead><tr><th>member</th><th>reads</th><th>from the pool</th></tr></thead><tbody>'
        +r.members.map(function(m){
          var held=poolAssigned(m.box);
          return '<tr><td><a href="#/member/'+encodeURIComponent(m.box)+'">'+esc(m.box)+'</a><div class="rosst">'+esc(m.agent)+'</div></td>'
            +'<td>'+live("creds",m.box,m.agent)+'</td><td><div class="rosst">'+(held.length?esc(held.join(", ")):'nothing assigned')+'</div></td></tr>';
        }).join('')+'</tbody></table>':'<div class="regnote">No member yet. The pool below takes credentials before the first one.</div>')
      +'</div>'
      +'<div class="pgsec"><div class="wt"><span class="dot"></span>THE POOL</div>'+poolSection()+'</div>';
    document.getElementById("pagebody").innerHTML=h;
    applyBusy();
  });
}
/* ---- one click handler for every page ------------------------------------------ */
function onPageClick(e){
  var t=e.target;
  var jb=t.closest("[data-job]");if(jb){onJobButton(jb);return;}
  var eb=t.closest("[data-eng]");if(eb)return onEngineClick(eb);
  var pb=t.closest("[data-pool-act]");if(pb)return onPoolClick(pb);
  var cb=t.closest("[data-cred]");if(cb)return pageCredSet(cb);
  /* A declared action (#900): asked, held and answered by one binder. */
  var ab=t.closest("[data-act]");
  if(ab&&ab.closest("#pagebody")){
    if(ab.dataset.act==="restart"){var rbx=(ab.dataset.scope||"").slice(4);return restartClick(rbx,dataOf(rbx));}
    var aname=ab.dataset.act;
    return actFire(ab,ab.dataset.service?{service:ab.dataset.service}:null).then(function(r){
      if(!(r&&r.ok))return r;
      return pageRefresh().then(function(){
        var el=document.querySelector('#pagebody [data-act="'+aname+'"]');
        if(el)actVerdict(actSlot(el),r);
        return r;
      });
    });
  }
  var b=t.closest("[data-pg]");if(!b)return;
  var what=b.dataset.pg,box=PAGE.box;
  if(what==="panel-suggest"){
    var pb2=document.querySelector('#pagebody [data-k="panel-bench"]'),pt=document.querySelector('#pagebody [data-k="panel-triage"]');
    if(pb2&&b.dataset.bench)pb2.value=b.dataset.bench;if(pt&&b.dataset.triage)pt.value=b.dataset.triage;return;
  }
  if(what==="panel-save"){
    var bench=(document.querySelector('#pagebody [data-k="panel-bench"]').value||"").replace(/,/g," ").split(/\s+/).filter(Boolean);
    var tri=(document.querySelector('#pagebody [data-k="panel-triage"]').value||"").trim();
    var pacts=b.closest(".regacts");
    return act("ov:panel","panel-set",{bench:bench,triage:tri}).then(function(r){
      return pgAfter(r,pacts,'#pagebody [data-pg="panel-save"]',"saved — panel "+(bench.join(", ")||"empty: the repositories decide")+"; it reaches each member at its next wake, or Upgrade now");});
  }
  if(what==="add-open"){var f=addForm();if(f){f.hidden=false;addNameSync();f.querySelector('[data-k="add-name"]').focus();}return;}
  if(what==="add-cancel"){var f2=addForm();if(f2)f2.hidden=true;return;}
  if(what==="add-save")return addSave();
  if(what==="size-plan"){
    if(!LIVE){setStatus("resizing is live-only — run the collector",true);return;}
    if(jobBusy()){setStatus("one job at a time on this host: "+jobDesc(JOBS.current)+" is running",true);return;}
    var sb=sizeRequest(box);if(sb)startJob(sb);return;
  }
  if(what==="logs")return openLogs(box,"");
  if(what==="scope-save"||what==="scope-inherit"){
    var blk=b.closest(".regblk"),kind=blk.dataset.kind;
    if(what==="scope-inherit"){
      if(!confirm("Clear "+box+"'s "+kind+" selection? It goes back to following the fleet's list, including any later widening."))return;
      return act("ov:reg","registry-inherit",{box:box,kind:kind}).then(function(r){
        return pgAfter(r,blk,'#pagebody .regblk[data-kind="'+kind+'"]',"saved — "+kind+" follows the fleet's list again");});
    }
    var entries=[].map.call(blk.querySelectorAll(".regopt input:checked"),function(i){return i.value;});
    return act("ov:reg","registry-override",{box:box,kind:kind,entries:entries}).then(function(r){
      return pgAfter(r,blk,'#pagebody .regblk[data-kind="'+kind+'"]',"saved — "+entries.length+" selected");});
  }
  if(what==="ed-save"){
    var sel=document.querySelector('#pagebody [data-k="ed-roles"]');
    var written=(sel.dataset.written||"").split(",").filter(Boolean);
    var checked=[].map.call(sel.querySelectorAll("input:checked"),function(i){return i.value;});
    var from=document.querySelector('#pagebody [data-k="ed-from"]').value.trim();
    var emsel=document.querySelector('#pagebody [data-k="ed-model"]'),emodel=emsel?emsel.value:null;
    var roles=rosterRoles(written,ROSTER_OPTS.roles,checked);
    var eacts=b.closest(".regacts");
    if(!roles.length){pgSay(eacts,{ok:false,error:"a member keeps at least one role"},"");return;}
    var gone=false;
    return rosterWrite(function(members){
      var hit=false;
      members.forEach(function(m){if(m.box===box){m.roles=roles;m.from=from;if(emodel!==null)m.model=emodel;hit=true;}});
      if(!hit){gone=true;return null;}
      return members;
    }).then(function(r){
      if(gone){pgSay(eacts,{ok:false,error:box+" is no longer on the roster"},"");return;}
      return pgAfter(r,eacts,'#pagebody [data-pg="ed-save"]',"saved — roles "+roles.join(", ")+(emodel!==null?" · model "+(emodel||"default"):""));
    },function(e){setStatus("save: "+e.message,true);pgSay(eacts,{ok:false,error:e.message},"");});
  }
  if(what==="remove"){
    if(!confirm("Remove "+box+" from the roster? Its box is left exactly as it is — not stopped, not deleted — but the console stops watching it and the host tick stops waking it."))return;
    var racts=b.closest(".regacts");
    return rosterWrite(function(members){return members.filter(function(m){return m.box!==box;});})
      .then(function(r){if(r&&r.ok){goto("#/members");return;}pgSay(racts,r,"");},
            function(e){setStatus("remove: "+e.message,true);pgSay(racts,{ok:false,error:e.message},"");});
  }
  if(what==="repo-add"||what==="repo-rm"){
    var rb=b.closest(".regblk"),k=rb.dataset.kind,r0=PAGE.data;
    if(!r0||!r0.fleet)return;
    var cur=r0.fleet[k].entries.slice();
    if(what==="repo-rm"){
      var repo=b.dataset.repo;
      if(!confirm("Remove "+repo+" from this fleet's "+k+" list?"))return;
      return repoWrite(k,cur.filter(function(x){return x!==repo;}),rb,"saved — "+repo+" removed");
    }
    var inp=rb.querySelector('[data-k="repo-new"]');
    var v=(inp.value||"").trim().replace(/^https?:\/\/github\.com\//,"").replace(/\.git$/,"").replace(/\/$/,"");
    if(!/^[A-Za-z0-9][A-Za-z0-9-]*\/[A-Za-z0-9._-]+$/.test(v)){setStatus("add repository: owner/repo",true);pgSay(rb,{ok:false,error:"owner/repo"},"");return;}
    if(cur.indexOf(v)>=0){pgSay(rb,{ok:false,error:v+" is already on the list"},"");return;}
    return repoWrite(k,cur.concat([v]),rb,"saved — 1 added ("+v+")");
  }
}
function onPageChange(e){
  if(onPoolChange(e))return;
  var t=e.target;
  if(onSizeChange(t))return;
  if(t.closest('[data-k="add-agent"],[data-k="add-roles"]'))return addNameSync();
  var sel=t.closest('[data-k="service"]');if(!sel)return;
  var tr=sel.closest("tr"),m=CREDS_OPTS.members.filter(function(x){return x.box===tr.dataset.box;})[0];
  if(m)tr.querySelector('[data-k="kind"]').innerHTML=credsKindOptions(m,sel.value);
}
function credsKinds(m,svc){return (m.services&&m.services[svc])||[];}
function credsKindOptions(m,svc){return credsKinds(m,svc).map(function(k){return '<option>'+esc(k)+'</option>';}).join('');}
/* A member's login, SET NEVER READ (#765): the field is cleared before the
   reply is read, and the reply is the box's own verdict. */
function pageCredSet(b){
  var tr=b.closest("tr"),box=tr.dataset.box,inp=tr.querySelector('[data-k="secret"]');
  var svc=tr.querySelector('[data-k="service"]').value,kind=tr.querySelector('[data-k="kind"]').value;
  var secret=inp.value,out=tr.querySelector(".credverdict");
  if(!secret.trim()){setStatus("credentials-set: paste the value first — nothing set",true);return;}
  /* A box another action holds keeps the value in its field: refused here. */
  if(boxBusy(box)){act("box:"+box,"credentials-set",{});return;}
  inp.value="";
  out.textContent="setting…";
  return act("box:"+box,"credentials-set",{box:box,service:svc,kind:kind,secret:secret}).then(function(r){
    /* Refused busy before anything was sent (round 11): the value goes back. */
    if(r&&r.busy&&!inp.value)inp.value=secret;
    secret="";
    out.textContent=(r&&(r.verdict||r.error))||"no answer";
    out.classList.toggle("bad",!(r&&r.ok));
  });
}
/* ---- the engine's GitHub App, on the Credentials page (#864) ------------------
   The engine is what reads GitHub from the host — the tick's board reads — and
   it reads as one GitHub App per host, never a member's login. Create runs
   GitHub's manifest flow: a form POSTed to GitHub, which sends the browser back
   to /engine/callback with a one-time code the floor turns into the App and its
   key. Paste takes an existing App's ID and key; the key field is cleared
   before the reply is read, and nothing on the page can show it back. */
var ENGINE={configured:false};
function engineSection(){
  var e=ENGINE||{},h='<div class="regnote"><b>Engine</b> — the host\'s own GitHub reads (the tick reads each board once for the whole fleet). '
    +'It reads as a GitHub App with read-only access, never as a member: members keep the logins below.';
  if(e.error)h+='<br><b>'+esc(e.error)+'</b>';
  if(e.configured){
    h+='<br>App: <b>'+esc(e.slug||"?")+'</b> (ID '+esc(String(e.id))+', owner '+esc(e.owner||"?")+') · '
      +(e.html_url?'<a href="'+esc(e.html_url)+'" target="_blank" rel="noopener">its page</a> · ':'')
      +'<a href="'+esc(e.install_url||"#")+'" target="_blank" rel="noopener">install it on more repositories</a>';
    var owners=e.owners||[];
    if(!(e.repos||[]).length)h+='<br>No fleet repository yet: once a fleet names one, this says whether the App can read it.';
    owners.forEach(function(o){h+='<br>'+(o.ok?'✓ ':'✗ ')+esc(o.owner)+(o.ok?' — readable':' — '+esc(o.error));});
    h+='</div><div class="regnote"><button class="lbtn" data-eng="remove">Remove</button> the App: the engine falls back to the host\'s own gh login, if it has one.</div>';
    return h;
  }
  h+='<br>None yet: until there is one, the tick reads with the host\'s own gh login, if it has one.</div>'
    +'<div class="regnote"><b>Create one</b> — GitHub asks you to confirm, then sends you back here. '
    +'Owner: <input class="rosin" id="eng-org" placeholder="your account — or an organization name" spellcheck="false" style="width:16em"> '
    +'<button class="lbtn" data-eng="create">Create GitHub App</button>'
    +'<br><b>Or use an existing App</b> — permissions'+enginePermsWords(e.permissions)+'. '
    +'App ID <input class="rosin" id="eng-id" inputmode="numeric" style="width:7em"> '
    +'private key <textarea class="rosin" id="eng-key" rows="2" spellcheck="false" autocomplete="off" placeholder="paste the .pem — never shown again" style="width:18em;vertical-align:middle"></textarea> '
    +'<button class="lbtn" data-eng="paste">Use it</button><div class="rosst" id="eng-verdict"></div></div>';
  return h;
}
/* The App's permissions, as the collector serves them (engine.status()
   always carries `permissions`, configured or not), never a copy in the page:
   the list grows server-side and this sentence follows. */
var ENGINE_PERM_WORDS={pull_requests:"pull requests",statuses:"commit statuses"};
function enginePermsWords(perms){
  var keys=Object.keys(perms||{});
  if(!keys.length)return ": as the collector lists them (it did not answer)";
  var ro=keys.every(function(k){return perms[k]==="read";});
  return (ro?" (all read-only): ":": ")+keys.map(function(k){
    var w=ENGINE_PERM_WORDS[k]||k.replace(/_/g," ");
    return ro?w:w+" ("+perms[k]+")";
  }).join(", ");
}
function enginePost(path,payload){
  return fetch(apiURL(path),{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify(payload||{})})
    .then(function(r){return r.json().catch(function(){return {ok:false,error:"HTTP "+r.status};});});
}
function onEngineClick(b){
  var what=b.dataset.eng;
  if(what==="create"){
    var org=(document.getElementById("eng-org")||{}).value||"";
    setStatus("engine: opening GitHub…",false);
    enginePost("/api/engine/manifest",{org:org.trim()}).then(function(r){
      if(!r.ok){setStatus("engine: "+(r.error||"could not start"),true);pgSay(b.parentNode,r,"");return;}
      var f=document.createElement("form");f.method="post";f.action=r.action;f.style.display="none";
      var i=document.createElement("input");i.type="hidden";i.name="manifest";i.value=r.manifest;f.appendChild(i);
      document.body.appendChild(f);f.submit();
    },function(){setStatus("engine: the floor did not answer",true);});
    return;
  }
  if(what==="paste"){
    var idEl=document.getElementById("eng-id"),keyEl=document.getElementById("eng-key"),out=document.getElementById("eng-verdict");
    var id=(idEl.value||"").trim(),key=keyEl.value||"";
    if(!id||!key.trim()){setStatus("engine: the App ID and its private key, both — nothing set",true);return;}
    keyEl.value="";out.textContent="checking with GitHub…";
    enginePost("/api/engine/app",{app_id:id,key:key}).then(function(r){
      key=null;
      if(!r.ok){out.textContent=r.error||"refused";setStatus("engine: "+(r.error||"refused"),true);return;}
      ENGINE=r.engine;setStatus("engine: App "+(ENGINE.slug||"")+" set",false);
      pageRefresh().then(function(){pgSay(document.getElementById("engsec"),{ok:true},"done — App "+(ENGINE.slug||"")+" set");});
    },function(){out.textContent="the floor did not answer — nothing known to be set";});
    return;
  }
  if(what==="remove"){
    if(!confirm("Remove the engine's GitHub App from this host? The tick falls back to the host's own gh login, if it has one."))return;
    enginePost("/api/engine/remove",{}).then(function(r){
      if(!r.ok){setStatus("engine: "+(r.error||"refused"),true);pgSay(b.parentNode,r,"");return;}
      ENGINE=r.engine;setStatus("engine: App removed",false);
      pageRefresh().then(function(){pgSay(document.getElementById("engsec"),r,"done — the App is removed");});
    });
  }
}
/* ---- the pool, on the Credentials page (#780) ------------------------------ */
function poolAssigned(box){
  var m=(POOL.members||[]).filter(function(x){return x.box===box;})[0];
  return (m&&m.creds)||[];
}
function poolEntriesOf(svc,agent){
  return (POOL.entries||[]).filter(function(e){return e.service===svc&&(svc!=="agent"||e.agent===agent);});
}
function poolAssignCell(m){
  var held=poolAssigned(m.box);
  var sel=function(svc,label){
    var cur=held.filter(function(x){return x.indexOf(svc+":")===0;})[0]||"";
    return '<select class="rosin" data-pool="'+svc+'"><option value="">'+label+': none</option>'
      +poolEntriesOf(svc,m.agent).map(function(e){return '<option value="'+esc(e.id)+'"'+(e.id===cur?' selected':'')+'>'+esc(e.id)+(e.login?' ('+esc(e.login)+')':'')+'</option>';}).join('')
      +'</select>';
  };
  return '<td>'+sel("gh","gh")+sel("agent",m.agent)+sel("tg","telegram")
    +'<div class="rosst">'+(held.length?'assigned: '+esc(held.join(", ")):'nothing assigned')+'</div>'
    +'<div class="actrow"><button class="lbtn" data-pool-act="assign" data-act="pool-assign" data-act-also="logout" data-scope="box:'+esc(m.box)+'" data-tip="assign the entries picked; none on a service it holds removes that login from its box">Assign</button>'
    +(held.length?' <button class="lbtn" data-pool-act="unassign" data-act="pool-unassign" data-scope="box:'+esc(m.box)+'" data-tip="unassign every entry; the box keeps the values it holds until they are set again">Clear</button>':'')+'</div>'
    +'<div class="rosst poolverdict"></div></td>';
}
function poolEntryRow(e){
  var who=e.service==="gh"?"answers as "+(e.login||"?"):e.service==="tg"?"telegram bot @"+(e.login||"?"):(e.agent+" "+e.kind);
  var refused=(e.members||[]).filter(function(m){return m.verdict&&!m.verdict.ok;}).map(function(m){return m.box;});
  var holders=(e.members||[]).length?(e.members||[]).map(function(m){
      return esc(m.box)+": "+(m.verdict?(m.verdict.ok?"✓":"✗")+" "+esc(m.verdict.text||""):"not delivered yet")+(m.owes?" · owes the current value":"");
    }).join("<br>"):"assigned to nobody";
  return '<tr class="poolrow" data-entry="'+esc(e.id)+'">'
    +'<td>'+esc(e.id)+'<div class="rosst">'+esc(who)+'</div><div class="rosst">set '+esc(e.set_at||"")+'</div></td>'
    +'<td><div class="rosst">'+holders+'</div>'
    /* Said ONCE on the entry, naming every member it feeds (#774). */
    +(refused.length?'<div class="rosst bad">refused on: '+esc(refused.join(", "))+' — rotate it</div>':'')+'</td>'
    +'<td><input class="rosin" data-k="pool-secret" type="password" autocomplete="new-password" spellcheck="false" placeholder="new value — never shown again">'
    +'<button class="lbtn" data-pool-act="rotate">Rotate</button> '
    +'<button class="lbtn" data-pool-act="rm"'+((e.members||[]).length?' disabled title="assigned — clear it from every member first"':'')+'>Remove</button>'
    +'<div class="rosst poolverdict"></div></td></tr>';
}
/* Every agent profile resolved here (#871), never only the roster's: an empty
   fleet adds its agent's login to the pool before its first member. */
function poolSection(){
  var agents={},src=CREDS_OPTS.agents||{};
  Object.keys(src).sort().forEach(function(a){if((src[a]||[]).length)agents[a]=src[a];});
  POOL.kinds=agents;
  var names=Object.keys(agents);
  return '<div class="regnote">The <b>pool</b>: a credential stored once on the host, assigned to members above, and carried to each box by the system — at hire, when the host tick wakes it, after a reset, and at once to every running member when you rotate. '
    +'One GitHub entry may feed several members only while their repositories do not overlap. A Telegram bot may feed any number of members, and every bot delivers the fleet\'s one group chat. Values are never shown back.'
    +(POOL.error?'<br><b>'+esc(POOL.error)+'</b>':'')+'</div>'
    /* The fleet's Telegram group chat (#788): one for the whole fleet, not a secret. */
    +'<div class="regnote poolchat">Telegram group chat: <input class="rosin" data-k="pool-chat" spellcheck="false" placeholder="-1001234567890" value="'+esc(POOL.tg_chat||"")+'">'
    +'<button class="lbtn" data-pool-act="chat">Set chat</button>'
    +(POOL.tg_chat?'':' <span class="rosst bad">not set — no telegram bot reaches a box until it is</span>')
    +'<span class="rosst poolverdict"></span></div>'
    +'<table class="rostbl"><thead><tr><th>entry</th><th>held by</th><th></th></tr></thead><tbody id="poollist">'
    +(POOL.entries||[]).map(poolEntryRow).join('')
    +'<tr class="pooladd"><td><select class="rosin" data-k="pool-svc"><option value="gh">gh</option>'+(names.length?'<option value="agent">agent</option>':'')+'<option value="tg">tg</option></select>'
    +'<input class="rosin" data-k="pool-name" placeholder="name" spellcheck="false"></td>'
    +'<td><select class="rosin" data-k="pool-agent" disabled>'+names.map(function(a){return '<option>'+esc(a)+'</option>';}).join('')+'</select>'
    +'<select class="rosin" data-k="pool-kind" disabled>'+((agents[names[0]]||[]).map(function(k){return '<option>'+esc(k)+'</option>';}).join(''))+'</select></td>'
    +'<td><input class="rosin" data-k="pool-secret" type="password" autocomplete="new-password" spellcheck="false" placeholder="paste — never shown again">'
    +'<button class="lbtn" data-pool-act="add">Add to the pool</button><div class="rosst poolverdict"></div></td></tr>'
    +'</tbody></table>';
}
/* A pool write that took: the page re-read, its verdict at the pool's head. */
function poolDone(r){
  return pageRefresh().then(function(){
    var t=document.getElementById("poollist");
    pgSay(t?t.parentNode.parentNode:null,r,"done — "+((r.lines&&r.lines.join(" · "))||"saved"));
  });
}
function poolSay(cell,r){
  var out=cell.querySelector(".poolverdict");if(!out)return;
  out.textContent=(r&&r.ok)?((r.lines&&r.lines.join(" · "))||"done"):"refused — "+replyWhy(r);
  out.classList.toggle("bad",!(r&&r.ok));
}
function onPoolClick(b){
  var tr=b.closest("tr"),what=b.dataset.poolAct;
  if(what==="assign"){
    /* "none" on a service the member holds is a REMOVAL (#898): asked, then
       the login is deleted from its box (crew logout) — never silently
       skipped, which is what Assign did with it before. */
    var abox=tr.dataset.box,aheld=poolAssigned(abox),drop=[];
    var apicked=[].map.call(tr.querySelectorAll("[data-pool]"),function(s){
      if(!s.value&&aheld.some(function(x){return x.indexOf(s.dataset.pool+":")===0;}))drop.push(s.dataset.pool);
      return s.value;}).filter(function(v){return v&&aheld.indexOf(v)<0;});
    var slot=actSlot(b);
    if(!apicked.length&&!drop.length){actVerdict(slot,{ok:false,error:"nothing changed — pick an entry, or none on a service to remove its login"});return;}
    var chain=apicked.length?act("box:"+abox,"pool-assign",{box:abox,entries:apicked}).then(function(r){poolSay(tr,r);return r;})
                            :Promise.resolve({ok:true});
    return chain.then(function(r){
      if(!(r&&r.ok)||!drop.length){if(r&&r.ok)poolDone(r);return r;}
      var next=function(i,last){
        if(i>=drop.length){poolDone(last);return last;}
        var svc=drop[i];
        return askConfirm(ACT_ASK.logout(abox,{service:svc})).then(function(c){
          if(!c.ok){actVerdict(actSlot(b),{ok:false,error:svc+": kept — nothing removed"});return next(i+1,last);}
          return act("box:"+abox,"logout",{box:abox,service:svc}).then(function(lr){actVerdict(actSlot(b),lr);return next(i+1,lr||last);});
        });
      };
      return next(0,r);
    });
  }
  if(what==="unassign"){
    var box=tr.dataset.box;
    if(!confirm("Clear "+box+"'s pool assignment? Its box keeps the values it holds until they are set again — none on one service, then Assign, removes that login."))return;
    return act("box:"+box,"pool-unassign",{box:box})
      .then(function(r){poolSay(tr,r);if(r&&r.ok)poolDone(r);});
  }
  if(what==="chat"){
    var row=b.closest(".poolchat"),chat=row.querySelector('[data-k="pool-chat"]').value.trim();
    if(!/^-?[0-9]{1,20}$/.test(chat)){setStatus("pool-chat: a Telegram chat id is digits, negative for a group",true);return;}
    return act("ov:pool","pool-chat",{chat:chat}).then(function(r){poolSay(row,r);if(r&&r.ok)poolDone(r);});
  }
  var inp=tr.querySelector('[data-k="pool-secret"]'),secret=inp?inp.value:"";
  if(what==="rm"){
    if(!confirm("Remove "+tr.dataset.entry+" from the pool? No box loses the value it holds."))return;
    return act("ov:pool","pool-rm",{entry:tr.dataset.entry}).then(function(r){poolSay(tr,r);if(r&&r.ok)poolDone(r);});
  }
  if(!secret.trim()){setStatus("pool-"+what+": paste the value first — nothing set",true);return;}
  /* Cleared BEFORE the request resolves, as a member's set is (#765). */
  inp.value="";
  var body;
  if(what==="rotate")body={entry:tr.dataset.entry,secret:secret};
  else{
    var svc=tr.querySelector('[data-k="pool-svc"]').value;
    body={service:svc,name:tr.querySelector('[data-k="pool-name"]').value.trim(),secret:secret};
    if(svc==="agent"){body.agent=tr.querySelector('[data-k="pool-agent"]').value;body.kind=tr.querySelector('[data-k="pool-kind"]').value;}
  }
  secret="";
  return act("ov:pool","pool-"+what,body).then(function(r){
    body.secret="";
    poolSay(tr,r);
    if(r&&r.ok)poolDone(r);
  });
}
function onPoolChange(e){
  var t=e.target;
  if(t.dataset.k==="pool-svc"){
    var row=t.closest("tr"),agent=t.value==="agent";
    row.querySelector('[data-k="pool-agent"]').disabled=!agent;
    row.querySelector('[data-k="pool-kind"]').disabled=!agent;
    return true;
  }
  if(t.dataset.k==="pool-agent"){
    t.closest("tr").querySelector('[data-k="pool-kind"]').innerHTML=((POOL.kinds||{})[t.value]||[]).map(function(k){return '<option>'+esc(k)+'</option>';}).join('');
    return true;
  }
  return false;
}
/* Pause/Resume is the box's crontab, not its power: the engine stops being
   woken, the box stays up and reachable. That is the reversible control an
   operator actually wants mid-incident. */
document.getElementById("a-pause").addEventListener("click",function(){
  if(!LIVE)return;var d=dataOf(BOX,ROOM);act("box:"+BOX,d.paused?"resume":"pause",{box:BOX});
});
document.getElementById("a-restart").addEventListener("click",function(){
  if(!LIVE)return;var box=BOX;
  restartClick(box,dataOf(BOX,ROOM));
});
/* A message starts a real one-shot session of the box's own vendor CLI, fired
   from the host. It is refused for an unreachable box — there is nothing to
   run it. */
/* A message (#930): a one-shot session of the box's own vendor CLI, fired from
   the host, and its REPLY read back. The action answers with the session's
   log; the thread shows the prompt, "working" until the fleet poll reports
   that session ended, then the reply from its log (/api/logs). The prompts
   are kept in this browser only — duty.log records the reply, not the ask.
   Refused for a box that is not running: there is nothing to run it. */
function sendMsg(src){
  if(!LIVE||VIEW!=="room")return;
  var inp=src||document.getElementById("c-in"),v=inp.value.trim();if(!v)return;
  var box=BOX;
  if(STATE==="offline"){setStatus("cannot message "+box+" — it is not running",true);return;}
  /* One message at a time (#930): the next waits for this one's reply. */
  if(msgPending(box))return;
  /* Busy keeps the prompt where it was typed: refused here, nothing is lost. */
  if(boxBusy(box))return act("box:"+box,"message",{});
  inp.value="";
  var e={prompt:v,at:Date.now(),log:"",state:"sending"};
  msgList(box).push(e);msgSave(box);paintThread();
  act("box:"+box,"message",{box:box,prompt:v}).then(function(r){
    /* Refused busy by the collector before this page knew (round 11): the
       prompt goes back where it was typed and the thread entry comes off —
       nothing was sent. A prompt typed meanwhile is not overwritten. */
    if(r&&r.busy){if(!inp.value)inp.value=v;msgDrop(box,e);return;}
    var row=(r&&r.results||[])[0]||{},m=String(row.out||"").match(/log (\S+\.log)/);
    if(r&&r.ok&&m){e.log=m[1].split("/").pop();e.state="working";}
    else{e.state="failed";e.reply=replyWhy(r);}
    msgSave(box);paintThread();
  });
}
/* A message still out: sending, or its session not yet reported ended. One
   whose session the poll has not reported in MSG_LOST is given up on — its
   reply, if any, is in Logs — so a lost session never locks the composer. */
var MSG_LOST=30*60*1000;
function msgPending(box){
  return msgList(box).some(function(e){return e.state==="sending"||(e.state==="working"&&Date.now()-e.at<MSG_LOST);});
}
/* The composer, desktop and phone: off while a message is out, while the box
   is busy or stopped, and on a page that is not served; the line under it
   says which. */
function composerState(){
  if(VIEW!=="room")return;
  var pend=LIVE&&msgPending(BOX),bb=LIVE&&boxBusy(BOX),off=STATE==="offline";
  var why=!LIVE?"Messaging needs a served page — run: crew floor":pend?UNIT()+" is answering — one message at a time; the next opens when its reply lands":bb?"busy: "+(bb.action||"an action")+" — the composer opens when it finishes":off?UNIT()+" is not running — Start it to message it":"";
  [["c-in","c-send","console2","c-note"],["pc-in",null,null,"pc-note"]].forEach(function(ids){
    var inp=document.getElementById(ids[0]);if(!inp)return;
    var dis=!!why;inp.disabled=dis;
    inp.placeholder=dis&&LIVE?(pend?"waiting for the reply…":"…"):LIVE?"Message "+UNIT()+"…":"Messaging needs a served page";
    var btn=ids[1]?document.getElementById(ids[1]):inp.parentNode.querySelector('[data-ph="send"]');if(btn)btn.disabled=dis;
    var box=ids[2]?document.getElementById(ids[2]):inp.closest(".pcompose");if(box)box.classList.toggle("busy",pend);
    var n=document.getElementById(ids[3]);if(n)n.textContent=why||(ids[1]?"Enter sends · Shift+Enter for a new line · one message at a time":"one message at a time");
  });
}
var MSGS={};
function msgKey(box){return "floor.msg."+(homeFleet()||"home")+"."+box;}
function msgList(box){
  if(!MSGS[box]){MSGS[box]=[];try{MSGS[box]=JSON.parse(localStorage.getItem(msgKey(box))||"[]")||[];}catch(x){}}
  return MSGS[box];
}
function msgSave(box){try{localStorage.setItem(msgKey(box),JSON.stringify(msgList(box).slice(-40).map(function(e){return {prompt:e.prompt,at:e.at,log:e.log,state:e.state==="sending"?"failed":e.state,reply:e.state==="failed"?e.reply:undefined};})));}catch(x){}}
function msgDrop(box,e){var l=msgList(box),i=l.indexOf(e);if(i>=0)l.splice(i,1);msgSave(box);paintThread();}
/* The thread: this browser's prompts, matched by log to the operator sessions
   the poll carries, oldest first, then any still waiting for their session. */
function threadHTML(box){
  var d=dataOf(box),ses=(d.sessions||[]).filter(function(x){return x.kind==="operator";}).slice().reverse();
  var mine=msgList(box),byLog={},h="";
  mine.forEach(function(e){if(e.log)byLog[e.log]=e;});
  var seen={};
  var bubble=function(prompt,e,s){
    var o=prompt?'<div class="msg me"><span>'+esc(prompt)+'</span></div>':'';
    if(s){
      var full=(MSGFULL[box]||{})[s.log],ok=s.out==="ok";
      var txt=full!==undefined?full:(s.reply||(s.acted==="no"?"(no reply)":""));
      o+='<div class="msg them'+(ok?'':' bad')+'"><small>'+esc(UNIT())+' · '+esc(ok?"replied":s.out)+' · '+fmtDur(s.dur)+'</small><span>'+esc(txt||"(empty)")+'</span>'
        +(full===undefined&&s.log?'<button class="msgmore" data-msglog="'+esc(s.log)+'">read the whole reply</button>':'')+'</div>';
    }else if(e){
      if(e.state==="failed")o+='<div class="msg them bad"><small>not sent</small><span>'+esc(e.reply||"refused")+'</span></div>';
      else o+='<div class="msg them wait"><small>'+esc(UNIT())+' · working <b class="msgel" data-at="'+e.at+'">'+fmtElapsed((Date.now()-e.at)/1000)+'</b></small><span class="dots"><i></i><i></i><i></i></span></div>';
    }
    return o;
  };
  ses.forEach(function(s){var e=s.log&&byLog[s.log];if(e)seen[s.log]=1;h+=bubble(e?e.prompt:"",e,s);});
  mine.forEach(function(e){if(e.log&&seen[e.log])return;if(e.state==="done")return;h+=bubble(e.prompt,e,null);});
  return h||'<div class="msgempty">No messages yet. A message runs one session of '+esc(UNIT())+'\'s own CLI on its box; its reply shows here when the session ends.</div>';
}
var MSGFULL={};
function paintThread(){
  var t=document.getElementById("msgthread");
  if(t&&VIEW==="room"){var atEnd=!t.dataset.box||t.dataset.box!==BOX||t.scrollHeight-t.scrollTop-t.clientHeight<60;t.dataset.box=BOX;t.innerHTML=threadHTML(BOX);if(atEnd)t.scrollTop=t.scrollHeight;}
  composerState();
  var pt=document.getElementById("pthread");if(pt&&VIEW==="room"){pt.innerHTML=threadHTML(BOX);pt.scrollTop=pt.scrollHeight;}
}
/* On each poll: a waiting message whose session the poll now reports ended
   has its whole reply read from its log, once. */
function msgPoll(){
  if(!LIVE)return;
  Object.keys(MSGS).forEach(function(box){
    var d=dataOf(box),ses=(d.sessions||[]).filter(function(x){return x.kind==="operator";});
    msgList(box).forEach(function(e){
      if(e.state!=="working"||!e.log)return;
      var s=ses.filter(function(x){return x.log===e.log;})[0];
      if(s){e.state="done";msgSave(box);msgFetch(box,e.log);}
      else if(Date.now()-e.at>=MSG_LOST){e.state="failed";e.reply="no reply reported in 30 minutes — its session may still be in Logs (7)";msgSave(box);}
    });
  });
  paintThread();
}
function msgFetch(box,log){
  fetch(apiURL("/api/logs?box="+encodeURIComponent(box)+"&file="+encodeURIComponent(log))).then(function(r){return r.text();}).then(function(t){
    (MSGFULL[box]=MSGFULL[box]||{})[log]=String(t||"").replace(/\s+$/,"").slice(-6000);paintThread();
  }).catch(function(){});
}
document.getElementById("stage").addEventListener("click",function(e){var b=e.target.closest("[data-msglog]");if(b&&VIEW==="room")msgFetch(BOX,b.dataset.msglog);});
setInterval(function(){[].forEach.call(document.querySelectorAll(".msgel"),function(x){x.textContent=fmtElapsed((Date.now()-(+x.dataset.at))/1000);});},1000);
document.getElementById("c-send").addEventListener("click",function(){sendMsg();});
document.getElementById("c-in").addEventListener("keydown",function(e){if(e.key==="Enter"&&!e.shiftKey){e.preventDefault();sendMsg();}else if(e.key==="Escape"){return;}e.stopPropagation();});
setInterval(function(){var c=document.getElementById("clock");if(c)c.textContent=clockStr();},1000);
refreshChrome();
var backBtn=document.getElementById("back");if(backBtn)backBtn.addEventListener("click",toFloor);
sceneClass();
resize();requestAnimationFrame(frame);
/* Ask for a snapshot immediately, then keep asking. A failure here is the
   normal case for `open index.html` and leaves the page in DEMO mode. */
pollFleet();setInterval(pollFleet,POLL_MS);
/* On the fleet poll's clock, and for one row: the VITALS summary. The editor
   never reads this cache — it re-reads on open — so a stale count here costs
   a row that is one poll old, never an edit applied to the wrong list. */
pollRegistries();setInterval(pollRegistries,POLL_MS);
/* A page's address (#870) opens that page, now or once the fleet answers. */
pageRoute();

/* ---- Fleet World's handle on the HUD (world/index.html only) ----
   setFleet: the fleet the HUD is on, with the snapshot the world already holds so the panels change at once;
   state: what the HUD shows, which the world follows (a member opened from Crew, [ and ], Esc). */
if(WORLDPAGE)window.FLOORAPP={
  setFleet:function(id,snap){var moved=FLEET_ID!==id;if(moved){FLEET_ID=id;dataCache={};}if(snap&&snap.units&&snap.units.length)applyFleet(snap);else pollFleet();
    if(typeof loadQueue==="function")loadQueue();if(typeof pollHost==="function")pollHost(true);
    /* a window already open (an address that named a member, read before the world knew its fleet) reads again, as that fleet's */
    if(moved&&PAGE.route)pageRefresh();},
  state:function(){return {view:VIEW,box:VIEW==="room"?BOX:"",fleet:FLEET_ID,live:LIVE,paged:document.body.classList.contains("paged"),route:location.hash};},
  nav:function(h){nav(h);},
  poll:function(){pollFleet();},
  /* the host's own jobs (#932), from the front's /api/jobs: up-all and down-all show their plan first and run it when
     confirmed; chair-init makes a host chair and runs at once */
  hostJob:function(body){if(jobBusy()){setStatus("one job at a time on this host: "+jobDesc(JOBS.current)+" is running",true);return Promise.resolve(null);}
    var f=FLEET_ID;FLEET_ID="";var p=startJob(body);FLEET_ID=f;return p;}
};
/* The page walks' hooks (test/browser.js): the shipped decisions a confirm()
   dialog or a tile cannot show — each member's state as the tiles split it, a
   member's alert badge, and the sentences before and after a restart (#486) —
   read from the functions the page runs, never reconstructed test-side. */
window.FLOORDEV={
  states:function(){var o={};ROSTER.forEach(function(u){o[UNITID(u)]=fleetState(u);});return o;},
  alert:function(box){var u=ROSTER.filter(function(x){return UNITID(x)===box;})[0];return u?alertOf(u):"";},
  alertData:function(d){return alertData(d);},
  fleetStateData:function(u,d){return fleetStateData(u,d);},
  restartPlan:function(box,d){return restartPlan(box,d);},
  cmdSay:function(action,results){return cmdSay(action,results);},
  cmdSayFail:function(action,results,why){return cmdSayFail(action,results,why);}
};
})();
