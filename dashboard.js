"use strict";
const $ = (selector) => document.querySelector(selector);
const fmt = (value) => Number(value || 0).toLocaleString("id-ID");
const pct = (a, b) => b ? (100 * a / b).toLocaleString("id-ID", { maximumFractionDigits: 1 }) + "%" : "—";
const esc = (value) => String(value ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const pam = (value) => /^\d{1,9}$/.test(String(value).trim()) && Number(value) > 0 ? String(value).trim().padStart(9, "0") : "";
const norm = (value) => String(value || "").trim().toUpperCase().replace(/\s+/g, " ");
const state = { view: "overview", region: "", period: "", interval: "monthly", role: "", payload: null, liveProfile: null, path: [], teamQuery: "", korlap: "", history: false, remainingPath: [], remainingPage: 0, remainingQuery: "", teamStatus: "", rosterSelected: "", week: "", outstandingPage: 0 };
let liveReqSeq = 0;
let liveLookupSeq = 0;
let pendingTeamFocus = null;
let summary;
let surveyIndex = new Map();
let masterIndex = new Map();
let fieldRoot;

const n = (value) => '<td class="num">' + fmt(value) + "</td>";
const empty = () => ({ canvassed: 0, interested: 0, installed: 0, assign: 0, outstanding: 0, cancel: 0, potential: 0, matched: 0, remaining: 0, verify: 0, master: 0, excluded: 0 });
function add(target, source, keys = Object.keys(empty())) {
  for (const key of keys) target[key] = (target[key] || 0) + (source[key] || 0);
  return target;
}
function panel(title, subtitle, body, action = "") {
  return '<section class="panel"><div class="panel-head"><div><h2>' + esc(title) + '</h2>' + (subtitle ? '<p class="subtitle">' + esc(subtitle) + '</p>' : '') + "</div>" + action + "</div>" + body + "</section>";
}
function barRows(rows, maximum) {
  const max = maximum || Math.max(1, ...rows.map((row) => row[1]));
  return '<div class="bar-list">' + rows.map(([name, value]) => '<div class="bar-row"><span>' + esc(name) + '</span><div class="bar-track"><div class="bar-fill" style="width:' + (100 * value / max) + '%"></div></div><strong class="number">' + fmt(value) + "</strong></div>").join("") + "</div>";
}
function metrics() {
  const regions = summary.regions.filter((row) => !state.region || row.name === state.region);
  const total = regions.reduce((result, row) => add(result, row), empty());
  if (!state.region) total.master = summary.totals.master;
  if (state.period) {
    for (const key of ["canvassed", "interested", "installed", "assign", "outstanding", "cancel"]) total[key] = 0;
    for (const row of summary.monthly.filter((row) => row.name === state.period && (!state.region || row.region === state.region))) {
      add(total, row, ["canvassed", "interested", "installed", "assign", "outstanding", "cancel"]);
    }
  }
  return total;
}
function kpis(total) {
  const cards = [
    ["Tercanvassing", total.canvassed, "PAM ID unik pada periode survei"],
    ["Berminat", total.interested, "Termasuk seluruh tahapan tindak lanjut"],
    ["Assign FA", total.assign, "Siap dijadwalkan pemasangan"],
    ["Outstanding", total.outstanding, "Berminat yang belum Assign FA"],
    ["Terpasang", total.installed, pct(total.installed, total.interested) + " konversi dari Berminat"],
    ["Sisa potensi", total.remaining, "Calon tindak lanjut; kelayakan belum seluruhnya terverifikasi"],
  ];
  return '<section class="kpis">' + cards.map(([label, value, note], i) => '<article class="kpi ' + (i === 5 ? "emphasis" : "") + '"><span class="kpi-label">' + label + '</span><div class="kpi-value">' + fmt(value) + '</div></article>').join("") + "</section>";
}
function trend() {
  const rows = new Map();
  const source = state.interval === "weekly" ? summary.weekly : summary.monthly;
  for (const row of (source || [])) {
    if (state.region && row.region !== state.region) continue;
    if (state.period && (state.interval === "weekly" ? row.month !== state.period : row.name !== state.period)) continue;
    if (!rows.has(row.name)) rows.set(row.name, empty());
    add(rows.get(row.name), row);
  }
  const points = [...rows].sort(([a], [b]) => a.localeCompare(b));
  const shown = state.interval === "weekly" ? points.slice(-18) : points;
  const max = Math.max(1, ...shown.map(([, row]) => row.interested));
  const chart = shown.length ? '<div class="chart" role="group" aria-label="Tren jumlah Berminat per periode">' + shown.map(([label, row]) =>
    '<button class="chart-column" data-chart-period="' + esc(label.slice(0, 7)) + '" title="' + esc(label) + " · " + fmt(row.interested) + ' Berminat"><span class="count">' + fmt(row.interested) + '</span><span class="chart-bar" style="height:' + Math.max(2, 145 * row.interested / max) + 'px"></span><span class="tick">' + esc(state.interval === "weekly" ? label.slice(8) + "/" + label.slice(5, 7) : label.slice(5) + "/" + label.slice(2, 4)) + "</span></button>").join("") + "</div>" : '<p class="empty">Tidak ada survei pada periode ini.</p>';
  return panel("Tren Berminat", state.interval === "weekly" ? "Minggu dimulai Senin. Grafik menampilkan 18 minggu terakhir pada cakupan ini." : "Berdasarkan tanggal survei. Klik batang untuk memfilter bulan.", chart + '<p class="legend">Angka menunjukkan PAM ID Berminat. Status pemasangan mengikuti tarikan terbaru.</p>');
}
function regionalTable() {
  const rows = summary.regions.filter((row) => !state.region || row.name === state.region).map((row) => {
    let metric = row;
    if (state.period) metric = { ...row, ...summary.monthly.filter((item) => item.region === row.name && item.name === state.period).reduce((result, item) => add(result, item), empty()), potential: row.potential, remaining: row.remaining };
    return '<tr><td><button class="table-link" data-region="' + esc(row.name) + '">Regional ' + esc(row.name) + "</button></td>" + ["canvassed", "interested", "assign", "outstanding", "installed", "remaining"].map((key) => n(metric[key])).join("") + '<td class="num">' + pct(metric.installed, metric.interested) + "</td></tr>";
  });
  return panel("Perbandingan regional", "Klik nama regional untuk memfilter dashboard. Sisa potensi memakai seluruh data Update pada wilayah master.",
    '<div class="table-wrap"><table><thead><tr><th>Regional</th>' + ["Canvassing", "Berminat", "Assign FA", "Outstanding", "Terpasang", "Sisa potensi", "Konversi"].map((x) => '<th class="num">' + x + "</th>").join("") + "</tr></thead><tbody>" + rows.join("") + "</tbody></table></div>");
}
function layeringDescription() {
 const l=summary.layering;
 return 'Seluruh DKI: '+fmt(l.pending)+' belum ada hasil pasti + '+fmt(l.notInterested)+' Tidak Berminat + '+fmt(l.rno)+' RNO = '+fmt(l.remaining)+' sisa calon tindak lanjut. Sebanyak '+fmt(l.merged)+' bangunan digabung dikarantina untuk verifikasi dan '+fmt(l.demolished)+' gusuran/relokasi dikeluarkan. Total Berminat seluruh canvassing '+fmt(summary.totals.interested)+'; yang beririsan dengan baseline '+fmt(l.baseline)+' adalah '+fmt(l.interested)+'. Cancel tetap bagian Berminat dan belum otomatis dikembalikan ke potensi.';
}
function overview() {
  const total = metrics();
  const stockNote = state.period ? " Kartu sisa potensi tetap memakai seluruh periode Update." : "";
  const text = '<div class="analysis-callout"><p><strong>Sisa calon tindak lanjut: ' + fmt(total.remaining) + ' PAM ID.</strong> Baseline ' + fmt(total.potential) + ' − Berminat dalam baseline ' + fmt(total.matched) + ' − dikeluarkan sementara ' + fmt(total.excluded) + '. Tidak Berminat dan RNO tetap termasuk calon tindak lanjut. Angka ini bukan jumlah kelayakan teknis yang sudah terverifikasi.' + stockNote + '</p></div>';
  const flow = panel("Tahapan pemberkasan", "Assign FA, Outstanding, Terpasang, dan Cancel merupakan bagian dari Berminat.", barRows([["Berminat", total.interested], ["Assign FA", total.assign], ["Outstanding", total.outstanding], ["Terpasang", total.installed], ["Cancel", total.cancel]], Math.max(1, total.interested)) + '<p class="note">Outstanding menunjukkan berkas Berminat yang belum Assign FA. Setelah kendalanya selesai, berkas masuk Assign FA untuk dijadwalkan.</p>');
  const stock = panel("Layering potensi berdasarkan PAM ID unik", "Master 212 ribu → FINAL FLAG Update Arriyadh → hasil dan tahapan terbaru. Angka mengikuti regional; seluruh periode.", barRows([["Baseline POTENSI", total.potential], ["Belum ada hasil pasti", total.verify], ["Tidak berminat / RNO", total.remaining - total.verify], ["Berminat dalam baseline", total.matched], ["Dikeluarkan sementara", total.excluded]]) + '<p class="note">' + esc(layeringDescription()) + '</p>');
  return kpis(total) + atlas() + potentialBridge() + text + '<div class="split">' + trend() + flow + "</div>" + regionalTable() + stock;
}
function atlas() {
  const ranked = [...summary.regions].sort((a,b) => b.remaining-a.remaining);
  const max = Math.max(1,...ranked.map(r=>r.remaining));
  const positions = {Barat:[170,140],Pusat:[298,170],Utara:[370,75],Timur:[435,260],Selatan:[280,325]};
  const polygons = ATLAS_GEOMETRY.map(shape => {
    const row = summary.regions.find(r=>r.name===shape.name);
    const shade = Math.round(225-180*row.remaining/max);
    const active = !state.region || state.region===shape.name;
    return '<g class="map-region" role="button" tabindex="0" data-map-region="'+esc(shape.name)+'" aria-label="Regional '+esc(shape.name)+', '+fmt(row.remaining)+' sisa calon potensi" aria-pressed="'+(state.region===shape.name)+'"><title>Regional '+esc(shape.name)+' · '+fmt(row.remaining)+' sisa calon potensi</title><path d="'+shape.path+'" fill="rgb('+shade+','+shade+','+shade+')" opacity="'+(active?1:0.3)+'" fill-rule="evenodd"/></g>';
  }).join('');
  const labels = ATLAS_GEOMETRY.map(shape=>{const r=summary.regions.find(r=>r.name===shape.name);const [x,y]=shape.label;return '<g class="map-label" transform="translate('+x+','+y+')"><rect x="-47" y="-18" width="94" height="43" rx="8"/><text text-anchor="middle"><tspan x="0" y="-1">'+esc(shape.name)+'</tspan><tspan x="0" y="16" class="map-count">'+fmt(r.remaining)+'</tspan></text></g>';}).join('');
  const map = '<div class="atlas-map"><svg viewBox="0 0 500 480" role="group" aria-label="Peta lima kota Jakarta. Klik atau tekan Enter pada wilayah untuk memfilter.">'+polygons+labels+'</svg></div><div class="map-legend"><span>Sisa calon potensi</span><i></i><span>Lebih sedikit → lebih banyak</span></div><p class="note">Batas kota: <a href="https://kspservices.big.go.id/satupeta/rest/services/RBI/Administrasi_AR_KabKota_50K/MapServer/0" target="_blank" rel="noopener">Badan Informasi Geospasial</a>. Peta menunjukkan lima kota daratan; bukan batas operasional area bisnis. Angka mengikuti pengelompokan regional pada sumber data.</p>';
  const ranking = '<div class="atlas-ranking">'+ranked.map((r,i)=>'<button class="rank-row '+(state.region===r.name?'selected':'')+'" data-region="'+esc(r.name)+'"><span class="rank-number">'+(i+1)+'</span><span class="rank-name">'+esc(r.name)+'<span class="rank-track"><i style="width:'+100*r.remaining/max+'%"></i></span></span><strong>'+fmt(r.remaining)+'</strong></button>').join('')+'</div>';
  return '<div class="atlas-grid">'+panel('Atlas Potensi Jakarta','Pilih wilayah untuk melihat cakupan regional.',map)+panel('Sisa Potensi per Regional','Norek / Nomen yang memiliki potensi berminat',ranking)+'</div>';
}
function potentialBridge() {
 const total=metrics();
 const values=[['Potensi Master',total.potential-total.excluded],['Berminat',total.matched],['Sisa Potensi',total.remaining]];
 return panel('Alur Potensi','', '<div class="potential-equation">'+values.map(([label,value],i)=>(i?'<span class="equation-symbol" aria-hidden="true">'+(i===1?'−':'=')+'</span>':'')+'<article><span>'+label+'</span><strong>'+fmt(value)+'</strong></article>').join('')+'</div>');
}
document.addEventListener('click', event=>{const region=event.target.closest('[data-map-region]');if(region){state.region=state.region===region.dataset.mapRegion?'':region.dataset.mapRegion;$('#region').value=state.region;state.path=[];resetDerived();render();}});
document.addEventListener('keydown',event=>{const region=event.target.closest('[data-map-region]');if(region&&['Enter',' '].includes(event.key)){event.preventDefault();region.dispatchEvent(new MouseEvent('click',{bubbles:true}));}});
function weekOf(date) {
  if (!date) return "";
  const value = new Date(date + "T00:00:00Z");
  value.setUTCDate(value.getUTCDate() - (value.getUTCDay() + 6) % 7);
  return value.toISOString().slice(0, 10);
}
function scopedSurvey(row) {
  return (!state.region || row[2] === state.region) &&
    (!state.period || row[1].startsWith(state.period)) &&
    (!state.week || weekOf(row[1]) === state.week);
}
function makeFieldTree() {
  const root = { children: new Map(), ...empty() };
  function nodes(path, metric) {
    let current = root;
    add(current, metric);
    for (const name of path) {
      if (!current.children.has(name)) current.children.set(name, { name, children: new Map(), ...empty() });
      current = current.children.get(name);
      add(current, metric);
    }
  }
  const interested = new Set(state.payload.survey.filter((r) => norm(r[6]) === "BERMINAT").map((r) => r[0]));
  for (const row of state.payload.master) {
    if (state.region && row[1] !== state.region) continue;
    const metric = empty();
    metric.master = 1;
    metric.potential = Number(row[13] === "POTENSI" && (row[14] === 1 || interested.has(row[0])));
    metric.matched = Number(row[13] === "POTENSI" && interested.has(row[0]));
    metric.remaining = Number(row[14] || 0);
    nodes([row[1] || "Konflik sumber", row[2] || "Area tidak tercatat", row[3] || "Kelurahan tidak tercatat", row[4] ? "RW " + row[4] : "RW tidak tercatat", row[5] ? "RT " + row[5] : "RT tidak tercatat"], metric);
  }
  for (const row of state.payload.survey.filter(scopedSurvey)) {
    const master = masterIndex.get(row[0]);
    const same = master && master[1] === row[2] && norm(master[2]) === norm(row[3]) && master[3] === row[4] && master[6] !== "KONFLIK SUMBER";
    const metric = empty();
    metric.canvassed = 1; metric.interested = Number(norm(row[6]) === "BERMINAT"); metric.installed = Number(row[7] === "Done");
    metric.assign = Number(row[7] === "Assign FA"); metric.outstanding = Number(row[7] === "Outstanding");
    nodes([row[2], row[3] || "Area tidak tercatat", row[4] || "Kelurahan tidak tercatat", same && master[4] ? "RW " + master[4] : "RW tidak tercatat", same && master[5] ? "RT " + master[5] : "RT tidak tercatat"], metric);
  }
  return root;
}
function potential() {
  if (!fieldRoot) fieldRoot = makeFieldTree();
  let node = fieldRoot;
  for (const key of state.path) node = node.children.get(key) || fieldRoot;
  const children = [...node.children.values()].sort((a, b) => b.remaining - a.remaining || a.name.localeCompare(b.name, "id", { numeric: true }));
  const breadcrumbs = '<div class="crumbs"><button data-path="-1">Seluruh wilayah</button>' + state.path.map((name, i) => '<span>›</span><button data-path="' + i + '">' + esc(name) + "</button>").join("") + "</div>";
  const columns = ["Potensi Awal", "Potensi Terupdate", "Canvassing", "Berminat", "Terpasang", "Sisa Potensi"];
  const keys = ["master", "potential", "canvassed", "interested", "installed", "remaining"];
  const table = '<div class="table-wrap" tabindex="0"><table class="field-table"><thead><tr><th>' + ["Regional", "Area bisnis", "Kelurahan", "RW", "RT"][state.path.length] + "</th>" + columns.map((c) => '<th class="num">' + c + "</th>").join("") + "</tr></thead><tbody>" + children.map((row) => '<tr><td>' + (row.children.size ? '<button class="table-link" data-drill="' + esc(row.name) + '">' + esc(row.name) + " ›</button>" : esc(row.name)) + "</td>" + keys.map((key) => key === "remaining" && row[key] ? '<td class="num"><button class="table-link remaining-count" data-remaining-open="' + esc(JSON.stringify([...state.path,row.name])) + '" aria-label="Lihat '+fmt(row[key])+' alamat sisa potensi di '+esc(row.name)+'">' + fmt(row[key]) + '</button></td>' : n(row[key])).join("") + "</tr>").join("") + "</tbody><tfoot><tr><td>Total cakupan</td>" + keys.map((key) => key === "remaining" && node[key] ? '<td class="num"><button class="table-link remaining-count" data-remaining-open="' + esc(JSON.stringify(state.path)) + '">' + fmt(node[key]) + '</button></td>' : n(node[key])).join("") + "</tr></tfoot></table></div>";
  return panel("Potensi sampai tingkat RT", "Regional → Area Bisnis → Kelurahan → RW → RT. Klik nama wilayah untuk rincian. Klik angka Sisa Potensi untuk daftar alamat dan Google Maps.", breadcrumbs + (children.length ? table : '<p class="empty">Tidak ada rincian lebih lanjut.</p>') + '<p class="note">Potensi Awal = seluruh PAM ID unik master. Potensi Terupdate = baseline POTENSI setelah pengeluaran gusuran dan karantina bangunan digabung. Sisa Potensi = Potensi Terupdate dikurangi Berminat yang PAM ID-nya ada dalam kelompok tersebut. Kolom Berminat menampilkan seluruh pencapaian canvassing, termasuk ID di luar kelompok potensi. Tidak Berminat dan RNO tetap calon tindak lanjut, bukan otomatis tidak layak. Kinerja survei mengikuti wilayah serta periode survei. RW/RT yang belum tercatat atau berbeda wilayah ditampilkan dalam kelompok tidak tercatat.</p>') + panel("Rekonsiliasi master", "Pencocokan menggunakan PAM ID unik dengan nol di depan dinormalisasi.", '<div class="stats-line"><span>PAM ID master <strong>' + fmt(summary.audit.masterUnique) + '</strong></span><span>Berminat di master <strong>' + fmt(summary.audit.interestInMaster) + '</strong></span><span>Berminat di luar master <strong>' + fmt(summary.audit.interestOutsideMaster) + '</strong></span></div><p class="note">' + fmt(summary.audit.conflictCount) + " PAM ID memiliki konflik antarbaris master. Rincian konflik tersedia melalui Cek Norek/Nomen dan tidak menambah potensi terverifikasi.</p>");
}
function locationLink(master) {
  const lat=master[16],lng=master[17];
  if (!Number.isFinite(lat)||!Number.isFinite(lng)||lat < -6.6 || lat > -5.8 || lng < 106.4 || lng > 107.2) return '<span class="note">Koordinat belum valid / belum tersedia</span>';
  const url='https://www.google.com/maps/search/?api=1&query='+encodeURIComponent(lat+','+lng);
  return '<a class="maps-link" href="'+url+'" target="_blank" rel="noopener noreferrer" referrerpolicy="no-referrer">Buka Google Maps</a><small class="coordinate-note">'+esc(lat)+', '+esc(lng)+'</small>';
}
function remainingLocations() {
 const pathFor=m=>[m[1]||'Konflik sumber',m[2]||'Area tidak tercatat',m[3]||'Kelurahan tidak tercatat',m[4]?'RW '+m[4]:'RW tidak tercatat',m[5]?'RT '+m[5]:'RT tidak tercatat'];
 const rows=state.payload.master.filter(m=>m[14]===1 && (!state.region||m[1]===state.region) && state.remainingPath.every((v,i)=>pathFor(m)[i]===v));
 const query=norm(state.remainingQuery);
 const filtered=rows.filter(m=>!query||norm([m[0],m[15],m[3]].join(' ')).includes(query)||m[0]===pam(query));
 const pages=Math.max(1,Math.ceil(filtered.length/50));state.remainingPage=Math.min(state.remainingPage,pages-1);
 const shown=filtered.slice(state.remainingPage*50,state.remainingPage*50+50);
 const controls='<div class="toolbar"><button data-view="potential">Kembali ke potensi wilayah</button><label class="wide">Cari PAM ID atau alamat<input id="remaining-query" value="'+esc(state.remainingQuery)+'" placeholder="Ketik lalu tekan Enter"></label></div>';
 const pagination='<div class="pagination"><span>'+fmt(filtered.length)+' hasil · halaman '+fmt(state.remainingPage+1)+' / '+fmt(pages)+'</span><button data-remaining-page="'+(state.remainingPage-1)+'" '+(!state.remainingPage?'disabled':'')+'>Sebelumnya</button><button data-remaining-page="'+(state.remainingPage+1)+'" '+(state.remainingPage>=pages-1?'disabled':'')+'>Berikutnya</button></div>';
 const table='<div class="table-wrap"><table class="locations-table"><thead><tr><th>PAM ID</th><th>Alamat master</th><th>Wilayah</th><th>Hasil terakhir</th><th>Lokasi</th></tr></thead><tbody>'+shown.map(m=>'<tr><td><button class="table-link" data-pam="'+esc(m[0])+'">'+esc(m[0])+'</button></td><td>'+esc(m[15]||'Alamat belum tercatat')+'</td><td>'+esc(m[3])+'<br><small>RW '+esc(m[4]||'—')+' / RT '+esc(m[5]||'—')+' · '+esc(m[2])+'</small></td><td>'+esc(m[6])+'</td><td>'+locationLink(m)+'</td></tr>').join('')+'</tbody></table></div>';
 return panel('Alamat Sisa Potensi',state.remainingPath.join(' / ')||state.region||'Seluruh DKI Jakarta',controls+'<p class="note">'+fmt(rows.length)+' PAM ID unik pada cakupan ini. Data memakai seluruh periode. Alamat: kolom M; koordinat: AL/AM master 212 ribu, dengan AH sebagai cadangan jika valid. Tautan membuka titik dari koordinat sumber, bukan hasil verifikasi lapangan. Google Maps terbuka hanya ketika Anda menekan tautan.</p>'+pagination+(shown.length?table:'<p class="empty">Tidak ada data yang sesuai.</p>')+pagination);
}
document.addEventListener('click',event=>{const b=event.target.closest('button');if(!b)return;if(b.dataset.remainingOpen!==undefined){state.remainingPath=JSON.parse(b.dataset.remainingOpen);state.remainingPage=0;state.remainingQuery='';state.view='locations';render();}if(b.dataset.remainingPage!==undefined){state.remainingPage=Math.max(0,Number(b.dataset.remainingPage));render();}});
document.addEventListener('change',event=>{if(event.target.id==='remaining-query'){state.remainingQuery=event.target.value;state.remainingPage=0;render();}});
function rosterRows() {
  const roster = new Map(state.payload.roster.map((row) => [norm(row.name), row]));
  const results = new Map(state.payload.roster.map((row) => [norm(row.name), { ...row, visits: 0, interest: 0, installed: 0, days: new Set() }]));
  for (const row of state.payload.survey.filter(scopedSurvey)) {
    const name = norm(row[5]);
    if (!results.has(name)) results.set(name, { name, korlap: "Di luar daftar saat ini", status: "Historis", visits: 0, interest: 0, installed: 0, days: new Set() });
    const person = results.get(name);
    person.visits += 1; person.interest += Number(norm(row[6]) === "BERMINAT"); person.installed += Number(row[7] === "Done");
    if (row[1]) person.days.add(row[1]);
  }
  return [...results.values()].filter((row) => state.history ? !roster.has(norm(row.name)) : roster.has(norm(row.name)));
}
function team() {
  const all = rosterRows();
  const people = all.filter((row) => (!state.teamQuery || norm(row.name).includes(norm(state.teamQuery))) && (!state.korlap || row.korlap === state.korlap) && (!state.teamStatus || row.status === state.teamStatus)).sort((a, b) => b.interest - a.interest || b.visits - a.visits);
  const options = (values, selected) => [...new Set(values)].sort().map((v) => '<option ' + (v === selected ? "selected" : "") + ' value="' + esc(v) + '">' + esc(v) + "</option>").join("");
  const weeks = state.payload.survey
    .filter((row) => (!state.region || row[2] === state.region) && (!state.period || row[1].startsWith(state.period)))
    .map((row) => weekOf(row[1])).filter(Boolean);
  const controls = '<div class="toolbar"><label class="wide">Cari surveyor<input id="team-query" value="' + esc(state.teamQuery) + '" placeholder="Nama surveyor"></label><label>Koordinator<select id="korlap"><option value="">Semua koordinator</option>' + options(all.map((r) => r.korlap), state.korlap) + '</select></label><label>Status roster<select id="team-status"><option value="">Semua status</option>' + options(all.map((r) => r.status), state.teamStatus) + '</select></label><label>Minggu survei<select id="team-week"><option value="">Semua minggu</option>' + options(weeks, state.week) + '</select></label><button id="history-toggle">' + (state.history ? "Lihat roster saat ini" : "Lihat nama historis") + "</button></div>";
  const table = '<div class="table-wrap"><table><thead><tr>' + ["Surveyor", "Koordinator", "Status", "Canvassing", "Berminat", "Terpasang", "Rasio pasang", "Hari teramati", "Survei / hari", "Berminat / hari"].map((v, i) => '<th class="' + (i > 2 ? "num" : "") + '">' + v + "</th>").join("") + "</tr></thead><tbody>" + people.map((row) => '<tr><td><button class="table-link" data-surveyor="' + esc(row.name) + '">' + esc(row.name) + "</button></td><td>" + esc(row.korlap) + "</td><td>" + esc(row.status) + "</td>" + n(row.visits) + n(row.interest) + n(row.installed) + '<td class="num">' + pct(row.installed, row.interest) + "</td>" + n(row.days.size) + '<td class="num">' + (row.days.size ? (row.visits / row.days.size).toFixed(1) : "—") + '</td><td class="num">' + (row.days.size ? (row.interest / row.days.size).toFixed(1) : "—") + "</td></tr>").join("") + "</tbody></table></div>";
  let weekly = "";
  if (state.rosterSelected) {
    const groups = new Map();
    for (const row of state.payload.survey.filter(scopedSurvey).filter((r) => norm(r[5]) === norm(state.rosterSelected) && r[1])) {
      const d = new Date(row[1] + "T00:00:00Z"); d.setUTCDate(d.getUTCDate() - (d.getUTCDay() + 6) % 7);
      const week = d.toISOString().slice(0, 10); const key = JSON.stringify([week, row[4]]);
      if (!groups.has(key)) groups.set(key, { week, village: row[4], ...empty() });
      const g = groups.get(key); g.canvassed++; g.interested += norm(row[6]) === "BERMINAT"; g.installed += row[7] === "Done";
    }
    weekly = panel("Produktivitas mingguan · " + state.rosterSelected, "Sebaran kelurahan berdasarkan tanggal survei.", '<div class="table-wrap"><table><thead><tr><th>Awal minggu</th><th>Kelurahan</th><th class="num">Canvassing</th><th class="num">Berminat</th><th class="num">Terpasang</th></tr></thead><tbody>' + [...groups.values()].sort((a, b) => b.week.localeCompare(a.week) || b.canvassed - a.canvassed).map((g) => "<tr><td>" + esc(g.week) + "</td><td>" + esc(g.village) + "</td>" + n(g.canvassed) + n(g.interested) + n(g.installed) + "</tr>").join("") + "</tbody></table></div>");
  }
  return panel("Pencapaian surveyor", (state.history ? "Nama historis di luar daftar terbaru." : fmt(state.payload.roster.length) + " surveyor pada sheet Nama Surveyor. Klik nama untuk melihat sebaran minggu dan kelurahan.") + " Diurutkan berdasarkan Berminat.", controls + table + '<p class="note">Produktivitas per hari memakai tanggal dengan aktivitas survei tercatat. Terpasang mengikuti surveyor asal pada data Update. Nilai ini tidak mengukur kehadiran atau kinerja tim pemasangan.</p>') + weekly;
}
function arrearsPanel(master) {
  if (!master || master[6] === "KONFLIK SUMBER") return '<section class="arrears-panel"><h3>Tunggakan dan Denda</h3><p class="note">Nilai belum tersedia karena PAM ID tidak ditemukan atau memiliki konflik pada master.</p></section>';
  const money=value=>value===null||value===undefined||value===""||!Number.isFinite(Number(value))?'Tidak tercatat':new Intl.NumberFormat('id-ID',{style:'currency',currency:'IDR',minimumFractionDigits:0,maximumFractionDigits:2}).format(Number(value));
  const discrepancy=master.slice(19,22).every(v=>v!==null&&v!==undefined&&v!==''&&Number.isFinite(Number(v)))&&Math.abs(Number(master[19])+Number(master[20])-Number(master[21]))>0.01;
  return '<section class="arrears-panel"><h3>Tunggakan dan Denda</h3><div class="arrears-grid">'+[['Total Tunggakan',master[19]],['Denda Keterlambatan',master[20]],['Total Tunggakan & Denda',master[21]],['Denda Ilegal (terpisah)',master[22]]].map(([label,value])=>'<article><span>'+label+'</span><strong>'+esc(money(value))+'</strong></article>').join('')+'</div><p class="note">Sumber: master 212 ribu, kolom Y, Z, AA, dan AB. Total mengikuti kolom AA; denda ilegal pada AB ditampilkan terpisah. Nilai sesuai file unggahan, bukan saldo tagihan real-time.</p>'+(discrepancy?'<p class="note">Perlu pemeriksaan: total AA pada sumber berbeda dari penjumlahan Y dan Z. Nilai sumber tetap ditampilkan.</p>':'')+'</section>';
}
function detailCard(id) {
  const survey = surveyIndex.get(id);
  const master = masterIndex.get(id);
  const conflict = state.payload.conflicts.find((row) => row.pam === id);
  if (!survey && !master) return '<article class="record"><h2>' + esc(id) + '</h2><p class="subtitle">Tidak ditemukan pada Update maupun master terbaru.</p></article>';
  const interested = survey && norm(survey[6]) === "BERMINAT";
  const remaining = master && Boolean(master[14]);
  const row = (label, value) => "<dt>" + esc(label) + "</dt><dd>" + esc(value || "Tidak tercatat") + "</dd>";
  const surveyPart = survey ? '<div><h3>Hasil canvassing</h3><dl>' + row("Minat", survey[6]) + row("Tahap", survey[7]) + row("Tanggal survei", survey[1]) + row("Surveyor", survey[5]) + row("Regional / area", survey[2] + " / " + survey[3]) + row("Kelurahan", survey[4]) + row("Tanggal Assign FA", survey[10]) + row("Tanggal terpasang", survey[11]) + row("Status berkas", survey[12]) + row("Kendala", survey[13]) + row("Alasan belum lengkap", survey[14]) + row("Flag ilegal", survey[15]) + row("Catatan lapangan", survey[16]) + row("Baris sheet Detail", survey[18]) + "</dl></div>" : '<div><h3>Hasil canvassing</h3><p class="subtitle">PAM ID ini belum ditemukan pada sheet Detail.</p></div>';
  let masterPart = master ? '<div><h3>Master potensi</h3><dl>' + row("Hasil layering terbaru", master[6]) + row("AP sumber sebelum layering", master[12]) + row("FINAL FLAG Update Arriyadh", master[13] || "Tidak ditemukan") + row("Sisa potensi", remaining ? "Ya — calon tindak lanjut, kelayakan belum dipastikan" : interested && master[13] === "POTENSI" ? "Dikeluarkan — sudah Berminat di Update" : "Tidak masuk POTENSI tersisa") + row("Regional / area", master[1] + " / " + master[2]) + row("Kelurahan", master[3]) + row("RW / RT", (master[4] || "Tidak tercatat") + " / " + (master[5] || "Tidak tercatat")) + row("Tarif", master[7]) + row("Kategori suplai", master[8]) + row("Baris master", master[11]) + row("Alamat", master[15] || "Belum tercatat") + "<dt>Lokasi</dt><dd>" + locationLink(master) + "</dd>" + "</dl></div>" : '<div><h3>Master potensi</h3><p class="subtitle">PAM ID tidak ada di master utama. Berminat tetap dihitung dalam kinerja Update dan tidak mengurangi stok master.</p></div>';
  if (conflict) masterPart = '<div><h3>Konflik antarbaris master</h3><p class="subtitle">Satu ID memiliki beberapa wilayah atau kategori. Setiap kandidat ditampilkan untuk pengecekan.</p>' + conflict.rows.map((r) => "<p>Baris " + esc(r[11]) + " · " + esc(r[1] + " / " + r[2] + " / " + r[3]) + " · " + esc(r[6]) + "</p>").join("") + "</div>";
  return '<article class="record"><h2>' + esc(id) + '</h2><div class="record-grid">' + surveyPart + masterPart + "</div>" + arrearsPanel(master) + "</article>";
}
function lookup() {
  return panel("Periksa PAM ID", "Loginkan satu atau beberapa PAM ID, dipisahkan spasi, koma, atau baris baru. Nol di depan boleh disertakan.", '<div class="toolbar"><label class="wide">PAM ID<textarea id="pam-query" rows="3" placeholder="Loginkan PAM ID"></textarea></label><button id="pam-search" class="primary">Cek Norek/Nomen</button></div><p class="note">Pencarian mencakup seluruh Update dan master, di luar filter regional/periode, agar ID tetap ditemukan.</p><div id="pam-results" aria-live="polite"></div>');
}
function outstanding() {
  const rows = state.payload.survey.filter(scopedSurvey).filter((row) => row[7] === "Outstanding");
  const reasons = new Map();
  for (const row of rows) {
    const category = row[13] || row[14] || row[12] || "Belum ada keterangan";
    reasons.set(category, (reasons.get(category) || 0) + 1);
  }
  const reasonTable = '<div class="table-wrap"><table><thead><tr><th>Keterangan sumber</th><th class="num">Jumlah</th></tr></thead><tbody>' +
    [...reasons].sort((a, b) => b[1] - a[1]).map(([label, count]) => '<tr><td>' + esc(label) + '</td>' + n(count) + '</tr>').join("") +
    '<tr><td><strong>Total Outstanding</strong></td>' + n(rows.length) + '</tr></tbody></table></div>';
  const page = Math.min(state.outstandingPage, Math.max(0, Math.ceil(rows.length / 50) - 1));
  state.outstandingPage = page;
  const visible = rows.slice(page * 50, page * 50 + 50);
  const table = '<div class="table-wrap"><table><thead><tr><th>PAM ID</th><th>Regional</th><th>Area bisnis</th><th>Kelurahan</th><th>Surveyor</th><th>Status berkas</th><th>Kendala</th></tr></thead><tbody>' +
    visible.map((row) => '<tr><td><button class="table-link" data-pam="' + esc(row[0]) + '">' + esc(row[0]) + '</button></td><td>' + esc(row[2]) + '</td><td>' + esc(row[3]) + '</td><td>' + esc(row[4]) + '</td><td>' + esc(row[5]) + '</td><td>' + esc(row[12]) + '</td><td>' + esc(row[13] || row[14] || "Belum ada keterangan") + '</td></tr>').join("") + '</tbody></table></div>';
  const pagination = '<div class="toolbar"><p class="note">Halaman ' + (page + 1) + ' dari ' + Math.max(1, Math.ceil(rows.length / 50)) + ' · ' + fmt(rows.length) + ' PAM ID</p><button data-outstanding-page="' + (page - 1) + '" ' + (page === 0 ? "disabled" : "") + '>Sebelumnya</button><button data-outstanding-page="' + (page + 1) + '" ' + ((page + 1) * 50 >= rows.length ? "disabled" : "") + '>Berikutnya</button></div>';
  return panel("Penjabaran Outstanding", "Menggunakan status Outstanding terkini. Setiap PAM ID masuk satu kelompok berdasarkan Flag Kendala, alasan belum lengkap, lalu status berkas.", reasonTable) +
    panel("Daftar berkas Outstanding", "Klik PAM ID untuk memeriksa hasil Update dan master.", pagination + table);
}
function method() {
  const classification = panel("Penjabaran hasil layering terbaru", "Seluruh DKI Jakarta, seluruh periode. Jumlah dihitung per PAM ID unik; konflik antarbaris dipisahkan.", '<div class="table-wrap"><table><thead><tr><th>Hasil terbaru per PAM ID</th><th class="num">PAM ID</th></tr></thead><tbody>' +
    Object.entries(summary.classification).sort((a, b) => b[1] - a[1]).map(([label, count]) => '<tr><td>' + esc(label) + '</td>' + n(count) + '</tr>').join("") +
    '</tbody><tfoot><tr><td>Total PAM ID master</td>' + n(summary.audit.masterUnique) + '</tr></tfoot></table></div>');
  return classification + panel("Sumber dan definisi indikator", "Seluruh angka berasal dari workbook terbaru; tanggal survei terakhir " + summary.surveyThrough + ".", '<div class="method-grid">' + [
    ["Potensi awal DKI Jakarta", fmt(summary.audit.masterRawRows) + " baris pada Potensi master 212Rb menjadi " + fmt(summary.audit.masterUnique) + " kunci PAM ID setelah normalisasi. Kolom AP asli disimpan sebagai jejak audit, bukan dipakai sebagai hasil akhir pembaruan."],
    ["Batas kepastian potensi", "Jumlah kelayakan teknis terverifikasi belum dapat dipastikan dari label POTENSI saja. Hasil AO terbaru diprioritaskan; jika kosong atau Belum Diketahui, digunakan FINAL FLAG Update Arriyadh. Tidak Berminat dan RNO tidak otomatis berarti tidak layak."],
    ["Sisa potensi", layeringDescription() + " Stok memakai seluruh periode dan wilayah master."],
    ["Tahapan pemberkasan", "Berminat bersumber dari kolom Q dan diperiksa terhadap Hasil Canvasing. Konfirmasi Pemasangan membagi Berminat menjadi Assign FA, Outstanding, Done, dan Cancel. Done berarti Terpasang."],
    ["Peran sheet Arriyadh", "Update Arriyadh berisi master pembanding lama dengan " + fmt(summary.referenceOldPotential) + " POTENSI. Potensi Arriyadh adalah pivot pembanding. Keduanya tidak dijumlahkan lagi ke master utama."],
    ["Data detail dan akses", "Summary tersedia sebelum login. Surveyor, rincian wilayah dan PAM ID berada dalam dataset terenkripsi yang dibuka setelah login. Pemegang akun dapat mengakses data detail yang berhasil didekripsi pada perangkatnya."],
  ].map(([title, text]) => "<article><h3>" + title + "</h3><p>" + text + "</p></article>").join("") + '</div><p class="note">' + fmt(summary.audit.conflictCount) + " kunci PAM ID master memiliki konflik antarbaris dan dicatat untuk pemeriksaan. Pengurangan ganda dicegah dengan pencocokan ID unik.</p>");
}
function render() {
  if (!summary) return;
  const allowedViews = state.liveProfile && Array.isArray(state.liveProfile.allowed_views)
    ? new Set(state.liveProfile.allowed_views)
    : state.role === "Surveyor"
      ? new Set(["overview", "atlas", "potential", "locations", "lookup"])
      : null;
  if (allowedViews && !allowedViews.has(state.view)) state.view = "overview";
  document.querySelectorAll("nav button").forEach((button) => {
    button.hidden = Boolean(allowedViews && !allowedViews.has(button.dataset.view));
    button.classList.toggle("active", button.dataset.view === state.view);
  });
  const titles = { overview: "Monitoring Kinerja RPD All Regional", atlas: "Peta Regional", locations: "Alamat Sisa Potensi", potential: "Potensi Regional", team: "Produktifitas Surveyor", outstanding: "Outstanding", lookup: "Cek Norek/Nomen", method: "Data Details" };
  $("#page-title").textContent = titles[state.view];
  $("#page-subtitle").textContent = "Monitoring produktivitas pemberkasan dan surveyor · seluruh regional Jakarta";
  $("#scope-tag").textContent = (state.region ? "Regional " + state.region : "Seluruh DKI Jakarta") + (state.period ? " · " + state.period : "");
  $("#feedback").textContent = "Survei sampai " + summary.surveyThrough + " · " + (state.period ? "Tahapan pada kohor survei " + state.period + ". Potensi memakai seluruh periode." : "Seluruh periode survei. Tahapan mengikuti tarikan terbaru.") + (state.week ? " Detail kinerja difilter ke minggu " + state.week + "." : "");
  const locked = ["locations", "potential", "team", "outstanding", "lookup"].includes(state.view) && !state.payload && !state.liveProfile;
  if (locked) {
    $("#content").innerHTML = '<section class="panel lock-panel"><p class="eyebrow">AKSES DETAIL</p><h2>Login untuk melihat rincian</h2><p class="subtitle">Akun dashboard membuka rincian potensi wilayah, surveyor, dan pengecekan PAM ID.</p><button class="primary" data-login>Login ke dashboard</button></section>';
  } else if (state.liveProfile && ["locations", "potential", "team", "outstanding"].includes(state.view)) {
    renderLiveView();
  } else {
    $("#content").innerHTML = ({ overview, locations: remainingLocations, atlas: () => kpis(metrics()) + atlas() + potentialBridge() + regionalTable(), potential, team, outstanding, lookup, method }[state.view])();
  }
  $("#interval-label").hidden = state.view !== "overview";
  $("#period").disabled = state.view === "lookup" || state.view === "locations" || state.view === "method";
}
function liveDetailCard(item) {
  const id = item.pam_id;
  const s = item.survey;
  const m = item.master;
  if (!s && !m) return '<article class="record"><h2>' + esc(id) + '</h2><p class="subtitle">Tidak ditemukan pada Update maupun master terbaru.</p></article>';
  const interested = s && norm(s.minat) === "BERMINAT";
  const remaining = m && Boolean(m.is_remaining);
  const row = (label, value) => "<dt>" + esc(label) + "</dt><dd>" + esc(value || "Tidak tercatat") + "</dd>";
  const formatPhone = (raw) => {
    const clean = String(raw || "").trim();
    const digits = clean.replace(/\D/g, "");
    if (digits.length < 7) return '<span class="note">Belum tercatat</span>';
    let intl = digits;
    if (digits.startsWith("0")) intl = "62" + digits.slice(1);
    else if (digits.startsWith("8")) intl = "62" + digits;
    const isMobile = intl.startsWith("628") && intl.length >= 10 && intl.length <= 15;
    const telHref = "tel:+" + intl;
    const waLink = isMobile ? ' · <a class="maps-link" href="https://wa.me/' + encodeURIComponent(intl) + '" target="_blank" rel="noopener noreferrer" referrerpolicy="no-referrer">WhatsApp</a>' : "";
    return '<a class="maps-link" href="' + telHref + '">' + esc(clean) + "</a>" + waLink;
  };
  const phoneVal = (s && s.phone) || (m && m.phone) || "";
  const surveyPart = s ? '<div><h3>Hasil canvassing</h3><dl>' + row("Minat", s.minat) + row("Tahap", s.tahap) + row("Tanggal survei", s.survey_date) + row("Surveyor", s.surveyor) + row("Regional / area", s.regional + " / " + s.area_bisnis) + row("Kelurahan", s.kelurahan) + "<dt>No. Telepon</dt><dd>" + formatPhone(phoneVal) + "</dd>" + row("Tanggal Assign FA", s.tgl_assign_fa) + row("Tanggal terpasang", s.tgl_terpasang) + row("Status berkas", s.status_berkas) + row("Kendala", s.flag_kendala) + row("Alasan belum lengkap", s.alasan_tidak_lengkap) + row("Flag ilegal", s.flag_illegal) + row("Catatan lapangan", s.catatan_lapangan) + row("Baris sheet Detail", s.source_row) + "</dl></div>" : '<div><h3>Hasil canvassing</h3><p class="subtitle">PAM ID ini belum ditemukan pada sheet Detail.</p></div>';
  const loc = (lat, lng) => (!Number.isFinite(lat) || !Number.isFinite(lng) || lat < -6.6 || lat > -5.8 || lng < 106.4 || lng > 107.2) ? '<span class="note">Koordinat belum valid / belum tersedia</span>' : '<a class="maps-link" href="https://www.google.com/maps/search/?api=1&query=' + encodeURIComponent(lat + "," + lng) + '" target="_blank" rel="noopener noreferrer" referrerpolicy="no-referrer">Buka Google Maps</a><small class="coordinate-note">' + esc(lat) + ", " + esc(lng) + "</small>";
  let masterPart = m ? '<div><h3>Master potensi</h3><dl>' + row("Hasil layering terbaru", m.layer_result) + row("AP sumber sebelum layering", m.ap_original) + row("FINAL FLAG Update Arriyadh", m.final_flag_arriyadh || "Tidak ditemukan") + row("Sisa potensi", remaining ? "Ya — calon tindak lanjut, kelayakan belum dipastikan" : interested && norm(m.final_flag_arriyadh) === "POTENSI" ? "Dikeluarkan — sudah Berminat di Update" : "Tidak masuk POTENSI tersisa") + row("Regional / area", m.regional + " / " + m.area_bisnis) + row("Kelurahan", m.kelurahan) + row("RW / RT", (m.rw || "Tidak tercatat") + " / " + (m.rt || "Tidak tercatat")) + row("Tarif", m.tarif) + row("Kategori suplai", m.supply_category) + row("Baris master", m.source_row) + row("Alamat", m.address || "Belum tercatat") + "<dt>No. Telepon</dt><dd>" + formatPhone(phoneVal) + "</dd><dt>Lokasi</dt><dd>" + loc(m.lat, m.lng) + "</dd></dl></div>" : '<div><h3>Master potensi</h3><p class="subtitle">PAM ID tidak ada di master utama. Berminat tetap dihitung dalam kinerja Update dan tidak mengurangi stok master.</p></div>';
  if (m && m.is_conflict && Array.isArray(m.conflict_rows)) {
    masterPart = '<div><h3>Konflik antarbaris master</h3><p class="subtitle">Satu ID memiliki beberapa wilayah atau kategori.</p>' + m.conflict_rows.map((r) => "<p>Baris " + esc(r.row) + " · " + esc(r.regional + " / " + r.area_bisnis + " / " + r.kelurahan) + " · " + esc(r.ap_original) + "</p>").join("") + "</div>";
  }
  const fakeMasterArr = m ? [m.pam_id, m.regional, m.area_bisnis, m.kelurahan, m.rw, m.rt, m.layer_result, m.tarif, m.supply_category, "", "", m.source_row, m.ap_original, m.final_flag_arriyadh, m.is_remaining ? 1 : 0, m.address, m.lat, m.lng, "", m.tunggakan, m.denda_keterlambatan, m.total_tunggakan, m.denda_illegal] : null;
  return '<article class="record"><h2>' + esc(id) + '</h2><div class="record-grid">' + surveyPart + masterPart + "</div>" + arrearsPanel(fakeMasterArr) + "</article>";
}
async function renderLiveLookup(ids) {
  const box = $("#pam-results");
  if (!box) return;
  const seq = ++liveLookupSeq;
  box.innerHTML = '<p class="note">Mencari ' + fmt(ids.length) + ' PAM ID secara live…</p>';
  try {
    const items = await window.RPDLive.rpc("lookup_pam_ids", { p_ids: ids });
    if (seq !== liveLookupSeq || !state.liveProfile) return;
    const currentBox = $("#pam-results");
    if (!currentBox) return;
    currentBox.innerHTML = items.length ? items.map(liveDetailCard).join("") : '<p class="empty">Tidak ditemukan.</p>';
  } catch (err) {
    if (seq !== liveLookupSeq || !state.liveProfile) return;
    const currentBox = $("#pam-results");
    if (currentBox) currentBox.innerHTML = '<p class="empty">' + esc(err.message) + "</p>";
  }
}
async function renderLiveView() {
  const seq = ++liveReqSeq;
  $("#content").innerHTML = '<section class="panel"><p class="note">Memuat data live dari Supabase…</p></section>';
  try {
    if (state.view === "potential") {
      let data;
      if (!state.path.length && !state.period && !state.week && summary && Array.isArray(summary.regions) && summary.regions.length) {
        const allowed = state.liveProfile && Array.isArray(state.liveProfile.allowed_regions) && state.liveProfile.allowed_regions.length ? new Set(state.liveProfile.allowed_regions) : null;
        const rows = summary.regions
          .filter((r) => (!allowed || allowed.has(r.name)) && (!state.region || r.name === state.region))
          .map((r) => ({ name: r.name, master: r.master || 0, potential: (r.remaining || 0) + (r.matched || 0), canvassed: r.canvassed || 0, interested: r.interested || 0, installed: r.installed || 0, remaining: r.remaining || 0, has_children: true }));
        if (!allowed && !state.region && summary.totals) {
          const sum = rows.reduce((acc, r) => ({
            master: acc.master + r.master, potential: acc.potential + r.potential, canvassed: acc.canvassed + r.canvassed,
            interested: acc.interested + r.interested, installed: acc.installed + r.installed, remaining: acc.remaining + r.remaining
          }), { master: 0, potential: 0, canvassed: 0, interested: 0, installed: 0, remaining: 0 });
          const tPot = (summary.totals.remaining || 0) + (summary.totals.matched || 0);
          const extra = {
            name: "Konflik sumber",
            master: Math.max(0, (summary.totals.master || 0) - sum.master),
            potential: Math.max(0, tPot - sum.potential),
            canvassed: Math.max(0, (summary.totals.canvassed || 0) - sum.canvassed),
            interested: Math.max(0, (summary.totals.interested || 0) - sum.interested),
            installed: Math.max(0, (summary.totals.installed || 0) - sum.installed),
            remaining: Math.max(0, (summary.totals.remaining || 0) - sum.remaining),
            has_children: true
          };
          if (extra.master || extra.canvassed || extra.remaining) rows.push(extra);
        }
        rows.sort((a, b) => (b.remaining - a.remaining) || a.name.localeCompare(b.name));
        const total = rows.reduce((acc, r) => ({
          master: acc.master + r.master, potential: acc.potential + r.potential, canvassed: acc.canvassed + r.canvassed,
          interested: acc.interested + r.interested, installed: acc.installed + r.installed, remaining: acc.remaining + r.remaining
        }), { master: 0, potential: 0, canvassed: 0, interested: 0, installed: 0, remaining: 0 });
        data = { rows, total };
      } else {
        const effRegion = state.region || (state.path[0] && state.path[0] !== "Konflik sumber" ? state.path[0] : "");
        data = await window.RPDLive.rpc("get_potential_drilldown", { p_region: effRegion, p_period: state.period, p_week: state.week, p_path: state.path });
      }
      if (seq !== liveReqSeq || !state.liveProfile) return;
      const children = data.rows || [];
      const node = data.total || empty();
      const breadcrumbs = '<div class="crumbs"><button data-path="-1">Seluruh wilayah</button>' + state.path.map((name, i) => '<span>›</span><button data-path="' + i + '">' + esc(name) + "</button>").join("") + "</div>";
      const columns = ["Potensi Awal", "Potensi Terupdate", "Canvassing", "Berminat", "Terpasang", "Sisa Potensi"];
      const keys = ["master", "potential", "canvassed", "interested", "installed", "remaining"];
      const table = '<div class="table-wrap" tabindex="0"><table class="field-table"><thead><tr><th>' + ["Regional", "Area bisnis", "Kelurahan", "RW", "RT"][state.path.length] + "</th>" + columns.map((c) => '<th class="num">' + c + "</th>").join("") + "</tr></thead><tbody>" + children.map((row) => '<tr><td>' + (row.has_children ? '<button class="table-link" data-drill="' + esc(row.name) + '">' + esc(row.name) + " ›</button>" : esc(row.name)) + "</td>" + keys.map((key) => key === "remaining" && row[key] ? '<td class="num"><button class="table-link remaining-count" data-remaining-open="' + esc(JSON.stringify([...state.path, row.name])) + '">' + fmt(row[key]) + '</button></td>' : n(row[key])).join("") + "</tr>").join("") + "</tbody><tfoot><tr><td>Total cakupan</td>" + keys.map((key) => key === "remaining" && node[key] ? '<td class="num"><button class="table-link remaining-count" data-remaining-open="' + esc(JSON.stringify(state.path)) + '">' + fmt(node[key]) + '</button></td>' : n(node[key])).join("") + "</tr></tfoot></table></div>";
      $("#content").innerHTML = panel("Potensi sampai tingkat RT", "Live Supabase · Regional → Area Bisnis → Kelurahan → RW → RT.", breadcrumbs + (children.length ? table : '<p class="empty">Tidak ada rincian lebih lanjut.</p>')) + panel("Rekonsiliasi master", "Pencocokan menggunakan PAM ID unik dengan nol di depan dinormalisasi.", '<div class="stats-line"><span>PAM ID master <strong>' + fmt(summary.audit.masterUnique) + '</strong></span><span>Berminat di master <strong>' + fmt(summary.audit.interestInMaster) + '</strong></span><span>Berminat di luar master <strong>' + fmt(summary.audit.interestOutsideMaster) + '</strong></span></div>');
    } else if (state.view === "locations") {
      const effLocRegion = state.region || (state.remainingPath[0] && state.remainingPath[0] !== "Konflik sumber" ? state.remainingPath[0] : "");
      let data = await window.RPDLive.rpc("get_remaining_locations", { p_region: effLocRegion, p_path: state.remainingPath, p_query: state.remainingQuery, p_page: state.remainingPage, p_page_size: 50 });
      if (seq !== liveReqSeq || !state.liveProfile) return;
      const pages = Math.max(1, Math.ceil((data.totalFiltered || 0) / 50));
      if (state.remainingPage >= pages) {
        state.remainingPage = pages - 1;
        data = await window.RPDLive.rpc("get_remaining_locations", { p_region: effLocRegion, p_path: state.remainingPath, p_query: state.remainingQuery, p_page: state.remainingPage, p_page_size: 50 });
        if (seq !== liveReqSeq || !state.liveProfile) return;
      }
      const shown = data.rows || [];
      const canLookup = !state.liveProfile || !Array.isArray(state.liveProfile.allowed_views) || state.liveProfile.allowed_views.includes("lookup");
      const loc = (lat, lng) => (!Number.isFinite(lat) || !Number.isFinite(lng) || lat < -6.6 || lat > -5.8 || lng < 106.4 || lng > 107.2) ? '<span class="note">Koordinat belum valid / belum tersedia</span>' : '<a class="maps-link" href="https://www.google.com/maps/search/?api=1&query=' + encodeURIComponent(lat + "," + lng) + '" target="_blank" rel="noopener noreferrer" referrerpolicy="no-referrer">Buka Google Maps</a><small class="coordinate-note">' + esc(lat) + ", " + esc(lng) + "</small>";
      const controls = '<div class="toolbar"><button data-view="potential">Kembali ke potensi wilayah</button><label class="wide">Cari PAM ID atau alamat<input id="remaining-query" value="' + esc(state.remainingQuery) + '" placeholder="Ketik lalu tekan Enter"></label></div>';
      const pagination = '<div class="pagination"><span>' + fmt(data.totalFiltered) + ' hasil · halaman ' + fmt(state.remainingPage + 1) + ' / ' + fmt(pages) + '</span><button data-remaining-page="' + (state.remainingPage - 1) + '" ' + (!state.remainingPage ? 'disabled' : '') + '>Sebelumnya</button><button data-remaining-page="' + (state.remainingPage + 1) + '" ' + (state.remainingPage >= pages - 1 ? 'disabled' : '') + '>Berikutnya</button></div>';
      const pamCell = (id) => canLookup ? '<button class="table-link" data-pam="' + esc(id) + '">' + esc(id) + '</button>' : esc(id);
      const table = '<div class="table-wrap"><table class="locations-table"><thead><tr><th>PAM ID</th><th>Alamat master</th><th>Wilayah</th><th>Hasil terakhir</th><th>Lokasi</th></tr></thead><tbody>' + shown.map((m) => '<tr><td>' + pamCell(m.pam_id) + '</td><td>' + esc(m.address || 'Alamat belum tercatat') + '</td><td>' + esc(m.kelurahan) + '<br><small>RW ' + esc(m.rw || '—') + ' / RT ' + esc(m.rt || '—') + ' · ' + esc(m.area_bisnis) + '</small></td><td>' + esc(m.layer_result) + '</td><td>' + loc(m.lat, m.lng) + '</td></tr>').join("") + '</tbody></table></div>';
      $("#content").innerHTML = panel("Alamat Sisa Potensi", state.remainingPath.join(" / ") || state.region || "Seluruh DKI Jakarta", controls + '<p class="note">' + fmt(data.totalScope) + ' PAM ID unik pada cakupan ini (live Supabase).</p>' + pagination + (shown.length ? table : '<p class="empty">Tidak ada data yang sesuai.</p>') + pagination);
    } else if (state.view === "team") {
      const data = await window.RPDLive.rpc("get_surveyor_productivity", { p_region: state.region, p_period: state.period, p_week: state.week, p_history: state.history, p_korlap: state.korlap, p_status: state.teamStatus, p_query: state.teamQuery });
      if (seq !== liveReqSeq || !state.liveProfile) return;
      const people = data.rows || [];
      const options = (values, selected) => (values || []).map((v) => '<option ' + (v === selected ? "selected" : "") + ' value="' + esc(v) + '">' + esc(v) + "</option>").join("");
      const controls = '<div class="toolbar"><label class="wide">Cari surveyor<input id="team-query" value="' + esc(state.teamQuery) + '" placeholder="Nama surveyor"></label><label>Koordinator<select id="korlap"><option value="">Semua koordinator</option>' + options(data.korlaps, state.korlap) + '</select></label><label>Status roster<select id="team-status"><option value="">Semua status</option>' + options(data.statuses, state.teamStatus) + '</select></label><label>Minggu survei<select id="team-week"><option value="">Semua minggu</option>' + options(data.weeks, state.week) + '</select></label><button id="history-toggle">' + (state.history ? "Lihat roster saat ini" : "Lihat nama historis") + "</button></div>";
      const table = '<div class="table-wrap"><table><thead><tr>' + ["Surveyor", "Koordinator", "Status", "Canvassing", "Berminat", "Terpasang", "Rasio pasang", "Hari teramati", "Survei / hari", "Berminat / hari"].map((v, i) => '<th class="' + (i > 2 ? "num" : "") + '">' + v + "</th>").join("") + "</tr></thead><tbody>" + people.map((row) => '<tr><td><button class="table-link" data-surveyor="' + esc(row.name) + '">' + esc(row.name) + "</button></td><td>" + esc(row.korlap) + "</td><td>" + esc(row.status) + "</td>" + n(row.visits) + n(row.interest) + n(row.installed) + '<td class="num">' + pct(row.installed, row.interest) + "</td>" + n(row.days) + '<td class="num">' + (row.days ? (row.visits / row.days).toFixed(1) : "—") + '</td><td class="num">' + (row.days ? (row.interest / row.days).toFixed(1) : "—") + "</td></tr>").join("") + "</tbody></table></div>";
      let weekly = "";
      if (state.rosterSelected) {
        const wRows = await window.RPDLive.rpc("get_surveyor_weekly", { p_surveyor: state.rosterSelected, p_region: state.region, p_period: state.period, p_week: state.week });
        if (seq !== liveReqSeq || !state.liveProfile) return;
        weekly = panel("Produktivitas mingguan · " + state.rosterSelected, "Sebaran kelurahan berdasarkan tanggal survei.", '<div class="table-wrap"><table><thead><tr><th>Awal minggu</th><th>Kelurahan</th><th class="num">Canvassing</th><th class="num">Berminat</th><th class="num">Terpasang</th></tr></thead><tbody>' + (wRows || []).map((g) => "<tr><td>" + esc(g.week) + "</td><td>" + esc(g.village) + "</td>" + n(g.canvassed) + n(g.interested) + n(g.installed) + "</tr>").join("") + "</tbody></table></div>");
      }
      $("#content").innerHTML = panel("Pencapaian surveyor", (state.history ? "Nama historis di luar daftar terbaru." : fmt(data.rosterCount) + " surveyor pada daftar aktif. Klik nama untuk melihat sebaran minggu dan kelurahan."), controls + table) + weekly;
      if (pendingTeamFocus !== null) {
        const input = $("#team-query");
        if (input) { input.focus(); input.setSelectionRange(pendingTeamFocus, pendingTeamFocus); }
        pendingTeamFocus = null;
      }
    } else if (state.view === "outstanding") {
      let data = await window.RPDLive.rpc("get_outstanding", { p_region: state.region, p_period: state.period, p_week: state.week, p_page: state.outstandingPage, p_page_size: 50 });
      if (seq !== liveReqSeq || !state.liveProfile) return;
      const total = data.total || 0;
      const maxPage = Math.max(0, Math.ceil(total / 50) - 1);
      if (state.outstandingPage > maxPage) {
        state.outstandingPage = maxPage;
        data = await window.RPDLive.rpc("get_outstanding", { p_region: state.region, p_period: state.period, p_week: state.week, p_page: state.outstandingPage, p_page_size: 50 });
        if (seq !== liveReqSeq || !state.liveProfile) return;
      }
      const canLookup = !state.liveProfile || !Array.isArray(state.liveProfile.allowed_views) || state.liveProfile.allowed_views.includes("lookup");
      const pamCell = (id) => canLookup ? '<button class="table-link" data-pam="' + esc(id) + '">' + esc(id) + '</button>' : esc(id);
      const reasonTable = '<div class="table-wrap"><table><thead><tr><th>Keterangan sumber</th><th class="num">Jumlah</th></tr></thead><tbody>' + (data.reasons || []).map((r) => '<tr><td>' + esc(r.label) + '</td>' + n(r.count) + '</tr>').join("") + '<tr><td><strong>Total Outstanding</strong></td>' + n(total) + '</tr></tbody></table></div>';
      const visible = data.rows || [];
      const table = '<div class="table-wrap"><table><thead><tr><th>PAM ID</th><th>Regional</th><th>Area bisnis</th><th>Kelurahan</th><th>Surveyor</th><th>Status berkas</th><th>Kendala</th></tr></thead><tbody>' + visible.map((row) => '<tr><td>' + pamCell(row.pam_id) + '</td><td>' + esc(row.regional) + '</td><td>' + esc(row.area_bisnis) + '</td><td>' + esc(row.kelurahan) + '</td><td>' + esc(row.surveyor) + '</td><td>' + esc(row.status_berkas) + '</td><td>' + esc(row.kendala) + '</td></tr>').join("") + '</tbody></table></div>';
      const pagination = '<div class="toolbar"><p class="note">Halaman ' + (state.outstandingPage + 1) + ' dari ' + Math.max(1, Math.ceil(total / 50)) + ' · ' + fmt(total) + ' PAM ID</p><button data-outstanding-page="' + (state.outstandingPage - 1) + '" ' + (state.outstandingPage === 0 ? "disabled" : "") + '>Sebelumnya</button><button data-outstanding-page="' + (state.outstandingPage + 1) + '" ' + ((state.outstandingPage + 1) * 50 >= total ? "disabled" : "") + '>Berikutnya</button></div>';
      $("#content").innerHTML = panel("Penjabaran Outstanding", "Live Supabase · status Outstanding terkini.", reasonTable) + panel("Daftar berkas Outstanding", "Klik PAM ID untuk memeriksa hasil Update dan master.", pagination + table);
    }
  } catch (err) {
    if (seq !== liveReqSeq) return;
    $("#content").innerHTML = '<section class="panel"><p class="empty">' + esc(err.message) + "</p></section>";
  }
}
function resetDerived() { fieldRoot = null;  }
function loginOpen() { $("#login-status").textContent = ""; $("#login-dialog").showModal(); $("#account").focus(); }
async function decryptEnvelope(account, password) {
  const envelope = await fetch("data.enc.json?v=" + encodeURIComponent(summary.version), { cache: "no-store" }).then((r) => { if (!r.ok) throw new Error("Data detail belum tersedia."); return r.json(); });
  const enc = new TextEncoder();
  const b64 = (value) => Uint8Array.from(atob(value), (char) => char.charCodeAt(0));
  const id = account.replace(/\s+/g, "").toLowerCase();
  const hash = [...new Uint8Array(await crypto.subtle.digest("SHA-256", enc.encode(id)))].map((b) => b.toString(16).padStart(2, "0")).join("").slice(0, 16);
  let wrapper = envelope.u[hash];
  if (!wrapper) {
    const response = await fetch("additional-accounts.json", { cache: "no-store" });
    if (response.ok) {
      const additional = await response.json();
      wrapper = additional.u && additional.u[hash];
    }
  }
  if (!wrapper) throw new Error("Akun atau kata sandi tidak cocok.");
  const base = await crypto.subtle.importKey("raw", enc.encode(id + "\n" + password.trim()), "PBKDF2", false, ["deriveKey"]);
  const wrappedKey = await crypto.subtle.deriveKey({ name: "PBKDF2", salt: b64(wrapper.s), iterations: 500000, hash: "SHA-256" }, base, { name: "AES-GCM", length: 256 }, false, ["decrypt"]);
  let bytes;
  try {
    const raw = await crypto.subtle.decrypt({ name: "AES-GCM", iv: b64(wrapper.i) }, wrappedKey, b64(wrapper.k));
    const key = await crypto.subtle.importKey("raw", raw, "AES-GCM", false, ["decrypt"]);
    bytes = await crypto.subtle.decrypt({ name: "AES-GCM", iv: b64(envelope.i) }, key, b64(envelope.c));
  } catch { throw new Error("Akun atau kata sandi tidak cocok."); }
  const text = await new Response(new Blob([bytes]).stream().pipeThrough(new DecompressionStream("gzip"))).text();
  const data = JSON.parse(text);
  if (data.schema !== 6 || data.version !== summary.version) throw new Error("Versi data belum cocok. Muat ulang halaman.");
  return { data, role: wrapper.r === "a" ? "Administrator" : wrapper.n || "Pengguna" };
}
function syncRegionOptions() {
  if (!summary) return;
  const allowed = state.liveProfile && Array.isArray(state.liveProfile.allowed_regions) && state.liveProfile.allowed_regions.length
    ? new Set(state.liveProfile.allowed_regions) : null;
  const list = summary.regions.filter((row) => !allowed || allowed.has(row.name));
  $("#region").innerHTML = (allowed && list.length === 1 ? "" : '<option value="">Semua regional</option>') +
    list.map((row) => '<option value="' + esc(row.name) + '">Regional ' + esc(row.name) + "</option>").join("");
  if (allowed && list.length === 1) {
    state.region = list[0].name;
    $("#region").value = state.region;
  } else if (allowed && state.region && !allowed.has(state.region)) {
    state.region = "";
    $("#region").value = "";
  }
}
async function login(event) {
  event.preventDefault();
  if (!summary) { $("#login-status").textContent = "Summary masih dimuat. Coba masuk setelah pemuatan selesai."; return; }
  $("#login-submit").disabled = true;
  const useLive = window.RPDLive && window.RPDLive.isEnabled();
  $("#login-status").textContent = useLive ? "Memverifikasi akun ke Supabase…" : "Mendekripsi data detail di perangkat ini…";
  try {
    if (useLive) {
      const profile = await window.RPDLive.signIn($("#account").value, $("#password").value);
      state.liveProfile = profile;
      state.role = profile.role;
      syncRegionOptions();
      $("#login-dialog").close(); $("#password").value = "";
      $("#login-open").hidden = true; $("#logout").hidden = false;
      $("#access-label").textContent = profile.display_name || profile.role;
      $("#access-description").textContent = (profile.role === "Surveyor" ? "Akses lihat Summary, Peta Regional, Potensi Regional, dan Cek Norek/Nomen." : "Detail live Supabase tersedia sesuai hak akses akun.") + (profile.allowed_regions && profile.allowed_regions.length ? " Regional: " + profile.allowed_regions.join(", ") + "." : "");
      resetDerived(); render();
    } else {
      const result = await decryptEnvelope($("#account").value, $("#password").value);
      state.payload = result.data; state.role = result.role;
      surveyIndex = new Map(state.payload.survey.map((row) => [row[0], row]));
      masterIndex = new Map(state.payload.master.map((row) => [row[0], row]));
      $("#login-dialog").close(); $("#password").value = "";
      $("#login-open").hidden = true; $("#logout").hidden = false;
      $("#access-label").textContent = result.role;
      $("#access-description").textContent = result.role === "Surveyor" ? "Akses lihat Summary, Peta Regional, Potensi Regional, dan Cek Norek/Nomen." : "Detail potensi, surveyor, dan PAM ID tersedia pada sesi ini.";
      resetDerived(); render();
    }
  } catch (error) { $("#login-status").textContent = error.message; }
  finally { $("#login-submit").disabled = false; }
}
document.addEventListener("click", (event) => {
  const button = event.target.closest("button");
  if (!button) return;
  if (button.dataset.view) { state.view = button.dataset.view; render(); }
  if (button.hasAttribute("data-login")) loginOpen();
  if (button.dataset.region) { state.region = button.dataset.region; $("#region").value = state.region; state.path = []; resetDerived(); render(); }
  if (button.dataset.chartPeriod) { state.period = button.dataset.chartPeriod; $("#period").value = state.period; resetDerived(); render(); }
  if (button.dataset.drill) { state.path.push(button.dataset.drill); render(); }
  if (button.dataset.path !== undefined) { state.path = state.path.slice(0, Number(button.dataset.path) + 1); render(); }
  if (button.dataset.surveyor) { state.rosterSelected = button.dataset.surveyor; render(); }
  if (button.id === "history-toggle") { state.history = !state.history; state.korlap = ""; state.teamStatus = ""; state.rosterSelected = ""; render(); }
  if (button.dataset.outstandingPage !== undefined) {
    state.outstandingPage = Number(button.dataset.outstandingPage); render();
  }
  if (button.dataset.pam) {
    if (state.liveProfile && Array.isArray(state.liveProfile.allowed_views) && !state.liveProfile.allowed_views.includes("lookup")) return;
    state.view = "lookup"; render();
    const qInput = $("#pam-query");
    if (qInput) qInput.value = button.dataset.pam;
    if (state.liveProfile) { renderLiveLookup([button.dataset.pam]); }
    else if ($("#pam-results")) { $("#pam-results").innerHTML = detailCard(button.dataset.pam); }
  }
  if (button.id === "pam-search") {
    const tokens = $("#pam-query").value.trim().split(/[\s,;]+/).filter(Boolean);
    const ids = [...new Set(tokens.map(pam).filter(Boolean))];
    if (!ids.length) { $("#pam-results").innerHTML = '<p class="empty">Loginkan PAM ID berupa angka.</p>'; }
    else if (ids.length > 100) { $("#pam-results").innerHTML = '<p class="empty">Maksimal 100 PAM ID untuk sekali pengecekan.</p>'; }
    else if (state.liveProfile) { renderLiveLookup(ids); }
    else { $("#pam-results").innerHTML = ids.map(detailCard).join(""); }
  }
});
document.addEventListener("change", (event) => {
  if (event.target.id === "region") { state.region = event.target.value; state.path = []; state.remainingPage = 0; state.outstandingPage = 0; resetDerived(); render(); }
  if (event.target.id === "period") { state.period = event.target.value; state.week = ""; state.outstandingPage = 0; resetDerived(); render(); }
  if (event.target.id === "interval") { state.interval = event.target.value; render(); }
  if (event.target.id === "korlap") { state.korlap = event.target.value; render(); }
  if (event.target.id === "team-status") { state.teamStatus = event.target.value; render(); }
  if (event.target.id === "team-week") { state.week = event.target.value; state.outstandingPage = 0; resetDerived(); render(); }
});
let searchTimer;
document.addEventListener("input", (event) => {
  if (event.target.id === "team-query") {
    state.teamQuery = event.target.value;
    const start = event.target.selectionStart;
    clearTimeout(searchTimer);
    searchTimer = setTimeout(() => {
      pendingTeamFocus = start;
      render();
      const input = $("#team-query");
      if (input) { input.focus(); input.setSelectionRange(start, start); pendingTeamFocus = null; }
    }, 200);
  }
});
$("#reset").onclick = () => { state.region = state.period = state.week = ""; state.path = []; state.remainingPage = 0; state.outstandingPage = 0; $("#region").value = $("#period").value = ""; resetDerived(); render(); };
$("#theme").onclick = () => { const dark = document.body.classList.toggle("dark"); $("#theme").textContent = dark ? "Light Mode" : "Dark Mode"; localStorage.setItem("rpd-theme-v6", dark ? "dark" : "light"); };
try { if (localStorage.getItem("rpd-theme-v6") === "dark") $("#theme").click(); } catch {}
$("#print").onclick = () => window.print();
$("#login-open").onclick = loginOpen;
$("#login-close").onclick = () => { $("#password").value = ""; $("#login-dialog").close(); };
$("#login-form").onsubmit = login;
$("#logout").onclick = () => {
  liveReqSeq++;
  liveLookupSeq++;
  pendingTeamFocus = null;
  if (window.RPDLive) window.RPDLive.signOut();
  state.payload = null; state.liveProfile = null; state.role = ""; state.view = "overview";
  state.teamQuery = state.korlap = state.teamStatus = state.rosterSelected = state.week = "";
  state.path = []; state.remainingPath=[];state.remainingQuery="";state.remainingPage=0; state.history = false;
  surveyIndex.clear(); masterIndex.clear(); syncRegionOptions(); resetDerived();
  $("#login-open").hidden = false; $("#logout").hidden = true;
  $("#access-label").textContent = "Summary";
  $("#access-description").textContent = "Login untuk melihat wilayah, surveyor, dan hasil pengecekan PAM ID.";
  render();
};
(async () => {
  try {
    if (window.RPDLive && window.RPDLive.isEnabled()) {
      try { summary = await window.RPDLive.fetchPublicSummary(); } catch {}
    }
    if (!summary) {
      const response = await fetch("public-summary.json", { cache: "no-store" });
      if (!response.ok) throw new Error("Summary belum dapat dimuat.");
      summary = await response.json();
    }
    syncRegionOptions();
    const periods = [...new Set(summary.monthly.map((row) => row.name))].filter((x) => /^\d{4}-\d{2}$/.test(x)).sort().reverse();
    for (const month of periods) $("#period").insertAdjacentHTML("beforeend", '<option value="' + month + '">' + month + "</option>");
    $("#source-date").textContent = "Survei sampai " + summary.surveyThrough;
    $("#footer-source").textContent = summary.source + " · Survei sampai " + summary.surveyThrough;
    render();
  } catch (error) { $("#feedback").textContent = error.message + " Muat ulang halaman untuk mencoba kembali."; }
})();



