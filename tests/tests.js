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

function fresh() { return { groups: [], members: [], invites: [], contributions: [], disbursements: [], audit: [] }; }

// Setup: mohamed admin of office, member of uni (khaled admin) and family (mother admin)
let s = fresh();
let office = BK.createGroup(s, { name: "زمايل المكتب", creatorId: "mohamed", creatorName: "محمد" }).group;
let uni = BK.createGroup(s, { name: "زمايل الجامعة", creatorId: "khaled", creatorName: "خالد" }).group;
let family = BK.createGroup(s, { name: "العيلة", creatorId: "mother", creatorName: "الحاجة" }).group;
check("create group ok", !!office && !!uni && !!family);
eq("creator is admin", BK.roleInGroup(s, office.id, "mohamed"), "admin");
check("empty group name rejected", !BK.createGroup(s, { name: " ", creatorId: "x" }).ok);

// Invites: only group admin invites
check("non-admin cannot invite", !BK.inviteMember(s, { groupId: uni.id, byUserId: "mohamed", name: "أحمد", userId: "ahmed" }).ok);
check("admin invites mohamed to uni", BK.inviteMember(s, { groupId: uni.id, byUserId: "khaled", name: "محمد", userId: "mohamed" }).ok);
check("admin invites ahmed to office", BK.inviteMember(s, { groupId: office.id, byUserId: "mohamed", name: "أحمد", userId: "ahmed" }).ok);
check("admin invites sara to office", BK.inviteMember(s, { groupId: office.id, byUserId: "mohamed", name: "سارة", userId: "sara" }).ok);
check("mother invites mohamed to family", BK.inviteMember(s, { groupId: family.id, byUserId: "mother", name: "محمد", userId: "mohamed" }).ok);
check("duplicate invite rejected", !BK.inviteMember(s, { groupId: office.id, byUserId: "mohamed", name: "أحمد", userId: "ahmed" }).ok);
eq("mohamed admin of office", BK.roleInGroup(s, office.id, "mohamed"), "admin");
eq("mohamed member of uni", BK.roleInGroup(s, uni.id, "mohamed"), "member");
eq("mohamed member of family", BK.roleInGroup(s, family.id, "mohamed"), "member");
eq("khaled not in office", BK.roleInGroup(s, office.id, "khaled"), null);
eq("mohamed in 3 groups", BK.groupsForUser(s, "mohamed").length, 3);
eq("khaled in 1 group", BK.groupsForUser(s, "khaled").length, 1);

// Contributions scoped per group, enter total immediately
let r = BK.addContribution(s, { groupId: office.id, memberId: "ahmed", memberName: "أحمد", type: "sadaqah", amount: 500, date: "2026-12-05" });
check("contribution ok", r.ok);
check("no pending/status field", !("status" in r.contribution));
eq("office sadaqah balance immediate", BK.balance(s, office.id, "sadaqah"), 500);
eq("uni balance unaffected", BK.balance(s, uni.id, "sadaqah"), 0);
eq("family balance unaffected", BK.balance(s, family.id, "sadaqah"), 0);
check("non-member cannot contribute", !BK.addContribution(s, { groupId: office.id, memberId: "khaled", type: "sadaqah", amount: 5, date: "2026-12-05" }).ok);
check("zero amount rejected", !BK.addContribution(s, { groupId: office.id, memberId: "ahmed", type: "sadaqah", amount: 0, date: "2026-12-05" }).ok);
check("bad type rejected", !BK.addContribution(s, { groupId: office.id, memberId: "ahmed", type: "other", amount: 5, date: "2026-12-05" }).ok);

// Separate zakat/sadaqah per group
BK.addContribution(s, { groupId: office.id, memberId: "sara", memberName: "سارة", type: "zakat", amount: 2000, date: "2026-12-06" });
BK.addContribution(s, { groupId: uni.id, memberId: "mohamed", memberName: "محمد", type: "sadaqah", amount: 700, date: "2026-12-06" });
eq("office zakat separate", BK.balance(s, office.id, "zakat"), 2000);
eq("office sadaqah still 500", BK.balance(s, office.id, "sadaqah"), 500);
eq("uni sadaqah own", BK.balance(s, uni.id, "sadaqah"), 700);
eq("uni zakat zero", BK.balance(s, uni.id, "zakat"), 0);

// Disbursement: only that group's admin, capped by that group's type balance
check("member cannot disburse", !BK.addDisbursement(s, { groupId: office.id, by: "ahmed", type: "sadaqah", category: "إطعام", amount: 100, date: "2026-12-10" }).ok);
check("admin of another group cannot disburse here", !BK.addDisbursement(s, { groupId: office.id, by: "khaled", type: "sadaqah", category: "إطعام", amount: 100, date: "2026-12-10" }).ok);
check("over group balance rejected even if other group has money",
  !BK.addDisbursement(s, { groupId: uni.id, by: "khaled", type: "zakat", category: "علاج", amount: 1, date: "2026-12-10" }).ok);
check("over type balance rejected", !BK.addDisbursement(s, { groupId: office.id, by: "mohamed", type: "sadaqah", category: "إطعام", amount: 501, date: "2026-12-10" }).ok);
let d = BK.addDisbursement(s, { groupId: office.id, by: "mohamed", type: "sadaqah", category: "إطعام", amount: 500, date: "2026-12-10" });
check("exact-balance disbursement ok", d.ok);
eq("office sadaqah drained", BK.balance(s, office.id, "sadaqah"), 0);
eq("office zakat untouched", BK.balance(s, office.id, "zakat"), 2000);
eq("uni untouched by office disbursement", BK.balance(s, uni.id, "sadaqah"), 700);

// Secrecy per group
let seenByAhmed = BK.visibleContributions(s, office.id, "ahmed");
eq("member sees only own rows in group", seenByAhmed.length, 1);
check("other member amount never visible", !seenByAhmed.some(c => c.amount === 2000));
eq("group admin sees all group rows", BK.visibleContributions(s, office.id, "mohamed").length, 2);
eq("admin of uni sees uni rows", BK.visibleContributions(s, uni.id, "khaled").length, 1);
eq("mohamed as uni member sees only own uni row", BK.visibleContributions(s, uni.id, "mohamed").length, 1);
eq("non-member sees nothing", BK.visibleContributions(s, office.id, "khaled").length, 0);
eq("participant count office", BK.participantCount(s, office.id, "2026-12"), 2);
eq("participant count uni", BK.participantCount(s, uni.id, "2026-12"), 1);
eq("participant count family", BK.participantCount(s, family.id, "2026-12"), 0);

// Carry-over + report scoped per group
let s2 = fresh();
let g2 = BK.createGroup(s2, { name: "دائرة", creatorId: "a", creatorName: "أ" }).group;
BK.addContribution(s2, { groupId: g2.id, memberId: "a", type: "sadaqah", amount: 1000, date: "2026-11-05" });
BK.addDisbursement(s2, { groupId: g2.id, by: "a", type: "sadaqah", category: "علاج", amount: 300, date: "2026-11-20" });
BK.addContribution(s2, { groupId: g2.id, memberId: "a", type: "sadaqah", amount: 200, date: "2026-12-02" });
eq("carry-over balance", BK.balance(s2, g2.id, "sadaqah"), 900);
let rep = BK.monthReport(s2, g2.id, "2026-12");
eq("report contributed only Dec", rep.totalContributed, 200);
eq("report balance includes carry-over", rep.sadaqahBalance, 900);
let repOffice = BK.monthReport(s, office.id, "2026-12");
eq("office report total", repOffice.totalContributed, 2500);
eq("office report disbursed", repOffice.totalDisbursed, 500);

// Audit scoped per group
check("audit entries carry groupId", s.audit.every(a => !!a.groupId));
check("office audit has contribution+disbursement",
  s.audit.filter(a => a.groupId === office.id && a.action === "contribution").length === 2 &&
  s.audit.filter(a => a.groupId === office.id && a.action === "disbursement").length === 1);

// Admin transfer
check("member cannot transfer admin", !BK.transferAdmin(s, { groupId: office.id, byUserId: "ahmed", toUserId: "sara" }).ok);
check("transfer to self rejected", !BK.transferAdmin(s, { groupId: office.id, byUserId: "mohamed", toUserId: "mohamed" }).ok);
check("transfer to non-member rejected", !BK.transferAdmin(s, { groupId: office.id, byUserId: "mohamed", toUserId: "khaled" }).ok);
check("admin transfers to ahmed", BK.transferAdmin(s, { groupId: office.id, byUserId: "mohamed", toUserId: "ahmed" }).ok);
eq("ahmed now office admin", BK.roleInGroup(s, office.id, "ahmed"), "admin");
eq("mohamed now regular member", BK.roleInGroup(s, office.id, "mohamed"), "member");
eq("exactly one office admin", BK.groupMembers(s, office.id).filter(m => m.role === "admin").length, 1);
check("transfer in audit log", s.audit.some(a => a.groupId === office.id && a.action === "admin_transfer"));
check("old admin can no longer disburse", !BK.addDisbursement(s, { groupId: office.id, by: "mohamed", type: "zakat", category: "x", amount: 1, date: "2026-12-11" }).ok);
check("new admin sees all amounts", BK.visibleContributions(s, office.id, "ahmed").length === 2);
check("old admin sees only own now", BK.visibleContributions(s, office.id, "mohamed").length === 0);
// transfer back for later tests
BK.transferAdmin(s, { groupId: office.id, byUserId: "ahmed", toUserId: "mohamed" });
eq("transferred back", BK.roleInGroup(s, office.id, "mohamed"), "admin");

// Join path 1: invite link
check("non-admin cannot make invite link", !BK.createInviteLink(s, { groupId: office.id, byUserId: "ahmed" }).ok);
let link = BK.createInviteLink(s, { groupId: office.id, byUserId: "mohamed" });
check("admin makes invite link", link.ok && link.link.includes(link.invite.token));
check("bad token rejected", !BK.acceptInvite(s, { token: "nope", userId: "omar", name: "عمر" }).ok);
check("accept invite link joins fund", BK.acceptInvite(s, { token: link.invite.token, userId: "omar", name: "عمر" }).ok);
eq("omar now office member", BK.roleInGroup(s, office.id, "omar"), "member");
check("used link cannot be reused", !BK.acceptInvite(s, { token: link.invite.token, userId: "ali", name: "علي" }).ok);
let expired = BK.createInviteLink(s, { groupId: office.id, byUserId: "mohamed", expiresInDays: -1 });
check("expired link rejected", !BK.acceptInvite(s, { token: expired.invite.token, userId: "ali", name: "علي" }).ok);
// Join path 2: manual add by login name (already covered) records loginName
check("manual invite records login name", s.invites.some(i => i.loginName === "ahmed"));


// Wiring checks: real Supabase mode is default off-localhost; demo is opt-in/local
const schema = fs.readFileSync(path.join(__dirname, "..", "supabase", "schema.sql"), "utf8");
check("supabase project wired", html.includes("fjegakbniuwpasiuuxep.supabase.co") && html.includes("sb_publishable_"));
check("supabase CDN with fallback", html.includes("cdn.jsdelivr.net/npm/@supabase/supabase-js") && html.includes("unpkg.com/@supabase/supabase-js"));
check("demo only localhost/file/?demo=1", html.includes("demo=1") && html.includes("DEMO_MODE"));
check("auth UI present", !!window.document.getElementById("authCard") && !!window.document.getElementById("signUpBtn") && !!window.document.getElementById("signInBtn"));
check("login name + display name signup fields", !!window.document.getElementById("authLoginName") && !!window.document.getElementById("authDisplayName"));
["create_group","transfer_admin","accept_invite","add_member_by_login","claim_manual_invites","group_month_totals","group_balances"]
  .forEach(fn => check("frontend calls RPC " + fn, html.includes('"' + fn + '"')));
check("storage buckets used in frontend", html.includes('from("receipts")') && html.includes('from("disbursements")'));
check("schema creates buckets + storage policies",
  schema.includes("insert into storage.buckets") && schema.includes("receipts_read") && schema.includes("disb_photo_read_members"));
check("schema manual-add + claim RPCs", schema.includes("add_member_by_login") && schema.includes("claim_manual_invites"));
check("schema grants authenticated", schema.includes("to authenticated"));
check("schema secrecy RLS intact", schema.includes("member_id = auth.uid() or public.is_group_admin(group_id)"));
check("signups-off error explained in Arabic", html.includes("Allow new users to sign up"));
check("unauthenticated first paint is login, no demo dashboard",
  html.includes('<div class="card" id="authCard">') &&
  html.includes('id="demoBar" style="display:none"') &&
  html.includes('id="fundCard" style="display:none"') &&
  html.includes('<nav class="tabs" style="display:none">'));
check("demo behind explicit link only", html.includes('href="?demo=1"'));

// UI path (jsdom): demo seeds 3 groups, switcher works, role per group
const doc = window.document;
function fire(el) { el.dispatchEvent(new window.Event("change")); }
const userSel = doc.getElementById("userSelect");
const groupSel = doc.getElementById("groupSelect");
check("group switcher has mohamed's 3 groups", groupSel.options.length === 3);
check("mohamed admin badge in office", doc.getElementById("myRoleBadge").textContent.includes("مسؤول"));
check("admin tab visible in office", doc.getElementById("adminTab").style.display !== "none");
const officeTotal = Number(doc.getElementById("statMonthTotal").textContent.replace(/,/g, ""));
// switch to uni: mohamed is member there, admin tab hides, totals differ
groupSel.value = "g-uni"; fire(groupSel);
check("member badge in uni", doc.getElementById("myRoleBadge").textContent.includes("عضو"));
check("admin tab hidden in uni", doc.getElementById("adminTab").style.display === "none");
const uniTotal = Number(doc.getElementById("statMonthTotal").textContent.replace(/,/g, ""));
check("uni total differs from office total", uniTotal !== officeTotal);
// contribute via real controls in uni, enters uni total immediately
doc.getElementById("cAmount").value = "250";
doc.getElementById("cType").value = "sadaqah";
doc.getElementById("cSubmit").click();
setTimeout(() => {
  const after = Number(doc.getElementById("statMonthTotal").textContent.replace(/,/g, ""));
  eq("UI contribution enters group total immediately", after, uniTotal + 250);
  check("success message shown", doc.getElementById("msg").className.includes("ok"));
  // office total unchanged by uni contribution
  groupSel.value = "g-office"; fire(groupSel);
  eq("office total unchanged", Number(doc.getElementById("statMonthTotal").textContent.replace(/,/g, "")), officeTotal);
  // secrecy UI: ahmed in office must not see sara's amounts in my-contributions
  userSel.value = "ahmed"; fire(userSel);
  check("ahmed sees office+uni groups", groupSel.options.length === 2);
  check("ahmed admin tab hidden", doc.getElementById("adminTab").style.display === "none");
  // create group via UI: ahmed becomes its admin
  doc.getElementById("newGroupName").value = "دائرة اختبار";
  doc.getElementById("createGroup").click();
  check("created fund selected", groupSel.options[groupSel.selectedIndex].textContent === "دائرة اختبار");
  check("creator admin badge", doc.getElementById("myRoleBadge").textContent.includes("مسؤول"));
  check("admin tab visible in own group", doc.getElementById("adminTab").style.display !== "none");
  // invite via UI
  doc.getElementById("inviteName").value = "عضو جديد";
  doc.getElementById("inviteSubmit").click();
  check("invited member listed for admin", doc.getElementById("groupMembers").textContent.includes("عضو جديد"));
  // admin transfer via UI (ahmed admin of his new fund -> transfer to invited member)
  window.confirm = () => true;
  const tBtn = doc.querySelector(".transferAdmin");
  check("transfer button shown for member", !!tBtn);
  tBtn.click();
  check("after transfer ahmed is regular member", doc.getElementById("myRoleBadge").textContent.includes("عضو"));
  check("admin tab hidden after transfer", doc.getElementById("adminTab").style.display === "none");
  // invite link via UI (now as member it must fail gracefully in core; switch back to mohamed office)
  userSel.value = "mohamed"; fire(userSel);
  groupSel.value = "g-office"; fire(groupSel);
  doc.getElementById("inviteLinkSubmit").click();
  check("invite link generated in UI", doc.getElementById("inviteLinkOut").value.includes("?invite="));
  // over-balance disbursement via UI rejected (new group balance 0)
  doc.getElementById("dType").value = "sadaqah";
  doc.getElementById("dCategory").value = "اختبار";
  doc.getElementById("dAmount").value = "999999";
  doc.getElementById("dSubmit").click();
  setTimeout(() => {
    check("UI over-balance disbursement rejected", doc.getElementById("msg").className.includes("err"));
    console.log(pass + " PASS, " + fail + " FAIL");
    process.exit(fail ? 1 : 0);
  }, 50);
}, 50);
