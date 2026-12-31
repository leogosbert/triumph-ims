/* Laboratories page: a small laboratory drawn in 3D (isometric SVG, so it is sharp and light on any phone).
   Pick a room to light it up and read what happens there. */
(function () {
  const stage = document.querySelector("[data-lab-stage]");
  const rooms = document.querySelector("[data-lab-rooms]");
  const info = document.querySelector("[data-lab-info]");
  if (!stage || !rooms || !info) return;
  const U = 40; // pixels per metre
  const iso = (x, y, z = 0) => [(x - y) * U * 0.866, (x + y) * U * 0.5 - z * U];
  const pts = (a) => a.map((p) => iso(...p).map((n) => n.toFixed(1)).join(",")).join(" ");
  const shade = (hex, k) => {
    const n = parseInt(hex.slice(1), 16);
    return `rgb(${[n >> 16, (n >> 8) & 255, n & 255].map((c) => Math.min(255, Math.round(c * k))).join(",")})`;
  };
  const poly = (a, fill, extra = "") => `<polygon points="${pts(a)}" fill="${fill}" ${extra}/>`;
  /** A solid block: top, front-left and front-right faces. */
  const box = (x, y, z, w, d, h, c) =>
    poly([[x, y + d, z], [x + w, y + d, z], [x + w, y + d, z + h], [x, y + d, z + h]], shade(c, 0.78)) +
    poly([[x + w, y, z], [x + w, y + d, z], [x + w, y + d, z + h], [x + w, y, z + h]], shade(c, 0.58)) +
    poly([[x, y, z + h], [x + w, y, z + h], [x + w, y + d, z + h], [x, y + d, z + h]], c);
  /** An upright drum or bottle. */
  const drum = (x, y, z, r, h, c) => {
    const [cx, cy] = iso(x, y, z);
    const rx = r * U * 1.1, ry = rx * 0.55, H = h * U;
    return `<path d="M${cx - rx} ${cy - H}V${cy}A${rx} ${ry} 0 0 0 ${cx + rx} ${cy}V${cy - H}Z" fill="${shade(c, 0.72)}"/><ellipse cx="${cx}" cy="${cy - H}" rx="${rx}" ry="${ry}" fill="${c}"/>`;
  };
  const bench = (x, y, w, d) => box(x, y, 0, w, d, 0.8, "#dfe8f5") + box(x, y, 0.8, w, d, 0.07, "#3b4a63");
  const STEEL = "#aebccd", WHITE = "#f2f6fc", BLUE = "#2a66c9", GLASS = "#9fe3ff";

  // Rooms are listed in the order the sample goes through them; (x, y) is the back corner, in metres.
  const R = [
    { name: "Sample reception", icon: "clipboard", x: 0, y: 0, w: 4, d: 4,
      text: "Every bag gets a number, a weight and a line in the book, so results can never be mixed up.",
      need: ["Counter and shelves", "Floor scale", "Sample bags and tags", "Record book or computer"],
      art: () => box(0.3, 0.2, 0, 3.2, 0.5, 1.5, "#c5d2e4") + box(0.5, 0.25, 1.5, 0.5, 0.4, 0.35, "#d8b27a") + box(1.4, 0.25, 1.5, 0.5, 0.4, 0.35, "#d8b27a") + box(2.4, 0.25, 1.5, 0.5, 0.4, 0.35, "#c99c5c") + bench(0.8, 2.1, 2.2, 0.8) + box(1.2, 2.3, 0.87, 0.5, 0.4, 0.3, "#d8b27a") + box(2.1, 2.3, 0.87, 0.5, 0.4, 0.12, STEEL) },
    { name: "Sample preparation", icon: "gear", x: 4, y: 0, w: 4, d: 4,
      text: "The ore is dried, crushed and ground to a fine powder. Dust is pulled away at each machine to protect lungs and to keep samples clean.",
      need: ["Drying oven", "Jaw crusher and pulveriser", "Splitter and sieves", "Dust extraction and masks"],
      art: () => box(4.3, 0.3, 0, 1, 0.9, 1.6, STEEL) + box(5.7, 0.3, 0, 0.9, 0.9, 1, BLUE) + box(5.9, 0.5, 1, 0.5, 0.5, 0.4, "#4d86e0") + box(7, 0.3, 0, 0.7, 0.8, 1.2, "#7f90a8") + drum(7.35, 0.7, 1.2, 0.2, 0.5, STEEL) + bench(4.8, 2.3, 2.2, 0.7) + drum(5.3, 2.65, 0.87, 0.2, 0.2, "#d8b27a") + drum(6.2, 2.65, 0.87, 0.2, 0.2, "#c99c5c") },
    { name: "Weighing room", icon: "scale", x: 8, y: 0, w: 3, d: 4,
      text: "A small, exact amount of powder is weighed on a fine balance. This room stays quiet, with no draught and no shaking.",
      need: ["Analytical balance", "Heavy anti-vibration table", "Check weights", "Spatulas and weighing boats"],
      art: () => box(8.4, 0.5, 0, 2.1, 0.9, 0.85, "#8796ab") + box(8.7, 0.7, 0.85, 0.6, 0.5, 0.12, WHITE) + box(8.75, 0.75, 0.97, 0.5, 0.4, 0.5, GLASS) + box(9.8, 0.75, 0.85, 0.45, 0.4, 0.15, WHITE) + drum(9.4, 2.4, 0, 0.26, 0.5, BLUE) },
    { name: "Acid digestion", icon: "flask", x: 11, y: 0, w: 5, d: 4,
      text: "Acid is added under a fume hood and warmed on a hot plate until the metals go into solution. The hood carries the fumes to a scrubber.",
      need: ["Acid-proof fume hood and scrubber", "Hot plate and beakers", "Gloves, goggles and face shields", "Eyewash and safety shower"],
      art: () => box(11.4, 0.2, 0, 2.6, 1, 0.9, "#6e7f98") + box(11.4, 0.2, 0.9, 2.6, 1, 1.1, GLASS) + box(11.4, 0.2, 2, 2.6, 1, 0.15, WHITE) + drum(12.7, 0.7, 2.15, 0.18, 0.8, STEEL) + bench(14.4, 0.4, 1.2, 2.4) + drum(14.8, 1, 0.87, 0.13, 0.3, "#ffb454") + drum(15.2, 1.4, 0.87, 0.13, 0.3, "#8bf0c8") + drum(14.8, 2, 0.87, 0.13, 0.3, "#ffb454") + box(12, 2.6, 0, 0.7, 0.7, 0.12, "#3ecf8e") + drum(12.35, 2.7, 0.12, 0.05, 1.6, "#3ecf8e") },
    { name: "Instrument room", icon: "target", x: 4, y: 5, w: 4, d: 4,
      text: "The clear solution goes to an instrument that reads how much gold, copper and silver it holds, checked against known standards.",
      need: ["Atomic absorption instrument (AAS)", "Lamps for each metal", "Gas supply, stored safely", "Calibration standards"],
      art: () => bench(4.4, 5.3, 3.2, 1) + box(4.7, 5.5, 0.87, 1.6, 0.6, 0.6, WHITE) + box(5.2, 5.6, 1.47, 0.5, 0.4, 0.25, BLUE) + box(6.8, 5.6, 0.87, 0.5, 0.1, 0.45, "#1b2b4d") + drum(4.8, 8, 0, 0.17, 1.2, "#e05d5d") + drum(5.4, 8, 0, 0.17, 1.2, STEEL) },
    { name: "Office and results", icon: "sparkle", x: 0, y: 5, w: 4, d: 4,
      text: "Results are checked by a second person, signed and given to the customer as a certificate.",
      need: ["Desk, computer and printer", "Results records", "Certificate paper", "Lockable files"],
      art: () => box(0.4, 5.3, 0, 0.7, 1.2, 1.3, "#c5d2e4") + bench(1.7, 5.7, 1.8, 0.8) + box(2.3, 5.8, 0.87, 0.7, 0.08, 0.5, "#1b2b4d") + box(2.3, 7, 0, 0.55, 0.55, 0.5, BLUE) + box(2.3, 7.5, 0.5, 0.55, 0.08, 0.5, BLUE) },
    { name: "Chemical store", icon: "shield", x: 8, y: 5, w: 3, d: 4,
      text: "Acids are kept locked, cool and aired, standing in trays that hold any leak, and apart from anything they react with.",
      need: ["Ventilated acid cabinets", "Spill trays and spill kit", "Safety data sheets", "Lock and stock list"],
      art: () => box(8.3, 5.3, 0, 1.1, 0.7, 1.6, "#f5b544") + box(9.6, 5.3, 0, 1.1, 0.7, 1.6, BLUE) + box(8.5, 7, 0, 1.9, 1.1, 0.12, "#33415c") + drum(8.9, 7.5, 0.12, 0.22, 0.55, "#4d86e0") + drum(9.5, 7.5, 0.12, 0.22, 0.55, WHITE) + drum(10.05, 7.5, 0.12, 0.22, 0.55, "#4d86e0") },
    { name: "Waste treatment", icon: "drop", x: 11, y: 5, w: 5, d: 4,
      text: "Used acid is collected, neutralised and stored in closed drums until an approved collector takes it. Nothing goes to the ground.",
      need: ["Neutralising tank and lime", "pH meter", "Labelled waste drums", "Bunded floor that holds leaks"],
      art: () => box(11.3, 5.3, 0, 4.3, 3.3, 0.1, "#33415c") + drum(12.4, 6.4, 0.1, 0.65, 1.3, "#38a58f") + drum(14.1, 6, 0.1, 0.3, 0.75, "#f5b544") + drum(14.9, 6, 0.1, 0.3, 0.75, "#f5b544") + drum(14.1, 7.3, 0.1, 0.3, 0.75, BLUE) + drum(14.9, 7.3, 0.1, 0.3, 0.75, BLUE) },
  ];
  const WALL = 1.3, T = 0.12;
  const room = (r, i) => {
    const { x, y, w, d } = r;
    const g = 0.08; // a thin gap, so each room reads as its own tile
    return `<g class="room" data-room="${i}">
      ${poly([[x + g, y + g], [x + w - g, y + g], [x + w - g, y + d - g], [x + g, y + d - g]], "#1a3768", 'class="floor"')}
      ${box(x + g, y + g, 0, w - 2 * g, T, WALL, "#dbe6f6")}${box(x + g, y + g, 0, T, d - 2 * g, WALL, "#c3d2e8")}
      ${r.art()}</g>`;
  };
  const tag = (r, i) => {
    const [cx, cy] = iso(r.x + r.w - 0.75, r.y + r.d - 0.75, 0.05);
    return `<g class="pin" data-room="${i}"><circle cx="${cx}" cy="${cy}" r="17"/><text x="${cx}" y="${cy + 6}">${i + 1}</text></g>`;
  };
  // The sample's way: in at reception, along the corridor, round to the instrument and out as a result.
  const way = [[2, 3.4], [2, 4.5], [6, 4.5], [6, 3.4], [6, 4.5], [9.4, 4.5], [9.4, 3.4], [9.4, 4.5], [13.4, 4.5], [13.4, 3.8], [13.4, 4.5], [7.2, 4.5], [7.2, 6.8], [7.2, 4.5], [3.6, 4.5], [3.6, 6.8]];
  const path = way.map((p, i) => `${i ? "L" : "M"}${iso(p[0], p[1], 0.03).map((n) => n.toFixed(1)).join(" ")}`).join("");
  const order = R.map((r, i) => i).sort((a, b) => R[a].y - R[b].y || R[a].x - R[b].x);
  const [x0] = iso(0, 9), [x1] = iso(16, 0), [, y1] = iso(16, 9);
  stage.innerHTML = `<svg viewBox="${x0 - 14} -96 ${x1 - x0 + 28} ${y1 + 116}" role="img" aria-label="Drawing of a small laboratory with eight rooms">
    ${poly([[-0.2, -0.2], [16.2, -0.2], [16.2, 9.2], [-0.2, 9.2]], "#0f244c")}
    ${order.filter((i) => R[i].y === 0).map((i) => room(R[i], i)).join("")}
    <path class="way" d="${path}"/>
    ${order.filter((i) => R[i].y > 0).map((i) => room(R[i], i)).join("")}
    <circle class="sample" r="7"><animateMotion dur="22s" repeatCount="indefinite" path="${path}"/></circle>
    ${R.map(tag).join("")}</svg>`;
  if (matchMedia("(prefers-reduced-motion: reduce)").matches) stage.querySelector(".sample").remove();

  rooms.innerHTML = R.map((r, i) => `<button class="sim-route" data-room="${i}" aria-pressed="false"><b>${i + 1}</b><span>${r.name}</span></button>`).join("");
  let cur = -1;
  function pick(i, byHand) {
    cur = (i + R.length) % R.length;
    const r = R[cur];
    document.querySelectorAll("[data-room]").forEach((e) => {
      const on = Number(e.dataset.room) === cur;
      e.classList.toggle("on", on);
      if (e.tagName === "BUTTON") e.setAttribute("aria-pressed", on);
    });
    info.innerHTML = `<h3><svg aria-hidden="true"><use href="#i-${r.icon}"/></svg>${r.name}</h3><p>${r.text}</p><b>What it needs</b><ul>${r.need.map((n) => `<li>${n}</li>`).join("")}</ul>
      <div class="lab-nav"><button class="btn btn-glass btn-sm" data-step="-1">Back</button><small>${cur + 1} of ${R.length}</small><button class="btn btn-primary btn-sm" data-step="1">${cur === R.length - 1 ? "Start again" : "Next room"}</button></div>`;
    if (byHand && rooms.scrollWidth > rooms.clientWidth) {
      const b = rooms.children[cur];
      rooms.scrollTo({ left: b.offsetLeft - rooms.offsetLeft - 20, behavior: "smooth" });
    }
  }
  stage.closest(".lab").addEventListener("click", (e) => {
    const s = e.target.closest("[data-step]");
    if (s) {
      const dir = Number(s.dataset.step);
      pick(cur + dir, true);
      // The panel was redrawn: keep the keyboard where it was.
      info.querySelector(`[data-step="${dir}"]`).focus({ preventScroll: true });
      return;
    }
    const b = e.target.closest("[data-room]");
    if (b) pick(Number(b.dataset.room), true);
  });
  pick(0);
})();
