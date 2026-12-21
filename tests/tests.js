"use strict";
const fs = require("fs");
const path = require("path");
const { JSDOM } = require("jsdom");

let pass = 0, fail = 0;
function check(name, cond) {
  if (cond) { pass++; } else { fail++; console.log("FAIL: " + name); }
}
function eq(name, a, b) { check(name + " (got " + a + ", want " + b + ")", a === b); }

const html = fs.readFileSync(path.join(__dirname, "..", "index.html"), "utf8");
const dom = new JSDOM(html, { runScripts: "dangerously", url: "http://localhost/" });
const { window } = dom;
const BK = window.BK;
check("BK exposed", !!BK);

function fresh() { return { contributions: [], disbursements: [], audit: [] }; }

// 1. Contribution enters total immediately (no confirmation gate)
let s = fresh();
let r = BK.addContribution(s, { memberId: "m1", memberName: "أ", type: "sadaqah", amount: 500, date: "2026-12-05" });
check("contribution ok", r.ok);
eq("balance immediately includes it", BK.balance(s, "sadaqah"), 500);
eq("month total includes it", BK.monthReport(s, "2026-12").totalContributed, 500);
check("no pending/status field", !("status" in r.contribution));

// 2. Validation
check("zero amount rejected", !BK.addContribution(s, { memberId: "m1", type: "sadaqah", amount: 0, date: "2026-12-05" }).ok);
check("negative rejected", !BK.addContribution(s, { memberId: "m1", type: "sadaqah", amount: -5, date: "2026-12-05" }).ok);
check("bad type rejected", !BK.addContribution(s, { memberId: "m1", type: "other", amount: 5, date: "2026-12-05" }).ok);
check("missing date rejected", !BK.addContribution(s, { memberId: "m1", type: "sadaqah", amount: 5 }).ok);

// 3. Separate zakat/sadaqah balances
BK.addContribution(s, { memberId: "m2", memberName: "ب", type: "zakat", amount: 2000, date: "2026-12-06" });
eq("sadaqah balance separate", BK.balance(s, "sadaqah"), 500);
eq("zakat balance separate", BK.balance(s, "zakat"), 2000);

// 4. Disbursement cannot exceed its type balance (even if other type has money)
check("over-balance sadaqah disbursement rejected",
  !BK.addDisbursement(s, { type: "sadaqah", category: "إطعام", amount: 501, date: "2026-12-10" }).ok);
let d = BK.addDisbursement(s, { type: "sadaqah", category: "إطعام", amount: 500, date: "2026-12-10" });
check("exact-balance disbursement ok", d.ok);
eq("sadaqah drained", BK.balance(s, "sadaqah"), 0);
eq("zakat untouched", BK.balance(s, "zakat"), 2000);
check("disbursement needs category", !BK.addDisbursement(s, { type: "zakat", category: " ", amount: 1, date: "2026-12-10" }).ok);

// 5. Carry-over across months
let s2 = fresh();
BK.addContribution(s2, { memberId: "m1", type: "sadaqah", amount: 1000, date: "2026-11-05" });
BK.addDisbursement(s2, { type: "sadaqah", category: "علاج", amount: 300, date: "2026-11-20" });
BK.addContribution(s2, { memberId: "m1", type: "sadaqah", amount: 200, date: "2026-12-02" });
eq("carry-over balance", BK.balance(s2, "sadaqah"), 900);
eq("Dec report contributed only Dec", BK.monthReport(s2, "2026-12").totalContributed, 200);
eq("Dec report balance includes carry-over", BK.monthReport(s2, "2026-12").sadaqahBalance, 900);

// 6. Secrecy in client logic
let s3 = fresh();
BK.addContribution(s3, { memberId: "m1", memberName: "أحمد", type: "sadaqah", amount: 777, date: "2026-12-01" });
BK.addContribution(s3, { memberId: "m2", memberName: "سارة", type: "sadaqah", amount: 333, date: "2026-12-02" });
let seenByM1 = BK.visibleContributions(s3, { id: "m1", role: "member" });
eq("member sees only own rows", seenByM1.length, 1);
eq("member sees own amount", seenByM1[0].amount, 777);
check("other member amount never visible", !seenByM1.some(c => c.amount === 333));
let seenByAdmin = BK.visibleContributions(s3, { id: "admin", role: "admin" });
eq("admin sees all", seenByAdmin.length, 2);
eq("participant count without names", BK.participantCount(s3, "2026-12"), 2);
BK.addContribution(s3, { memberId: "m1", type: "zakat", amount: 100, date: "2026-12-03" });
eq("same member twice counts once", BK.participantCount(s3, "2026-12"), 2);

// 7. Month report breakdown
let rep = BK.monthReport(s3, "2026-12");
eq("report total", rep.totalContributed, 1210);
eq("report sadaqah", rep.sadaqahContributed, 1110);
eq("report zakat", rep.zakatContributed, 100);

// 8. Audit log written
check("audit entries exist", s3.audit.length === 3 && s3.audit.every(a => a.action === "contribution"));

// 9. UI path (jsdom): demo renders, contribution via real controls enters total immediately
const doc = window.document;
check("home stats rendered", doc.getElementById("statParticipants").textContent !== "");
const before = Number(doc.getElementById("statMonthTotal").textContent.replace(/,/g, ""));
doc.getElementById("cAmount").value = "250";
doc.getElementById("cType").value = "sadaqah";
doc.getElementById("cSubmit").click();
setTimeout(() => {
  const after = Number(doc.getElementById("statMonthTotal").textContent.replace(/,/g, ""));
  eq("UI contribution enters month total immediately", after, before + 250);
  check("success message shown", doc.getElementById("msg").className.includes("ok"));
  // secrecy in UI: switch to member2, my-contributions must not show member1's 250
  const sel = doc.getElementById("roleSelect");
  sel.value = "member2"; sel.dispatchEvent(new window.Event("change"));
  check("member2 UI does not show member1 amount", !doc.getElementById("myContributions").textContent.includes("250"));
  // admin tab hidden for member, visible for admin
  check("admin tab hidden for member", doc.getElementById("adminTab").style.display === "none");
  sel.value = "admin"; sel.dispatchEvent(new window.Event("change"));
  check("admin tab visible for admin", doc.getElementById("adminTab").style.display !== "none");
  check("admin sees amounts", doc.getElementById("adminContributions").textContent.includes("250"));
  // disbursement over balance via UI rejected
  doc.getElementById("dType").value = "zakat";
  doc.getElementById("dCategory").value = "اختبار";
  doc.getElementById("dAmount").value = "999999";
  doc.getElementById("dSubmit").click();
  setTimeout(() => {
    check("UI over-balance disbursement rejected", doc.getElementById("msg").className.includes("err"));
    console.log(pass + " PASS, " + fail + " FAIL");
    process.exit(fail ? 1 : 0);
  }, 50);
}, 50);
