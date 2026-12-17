const menu = document.querySelector(".menu-area");
const folio = document.querySelector(".folio");
const heading = document.querySelector("#heading");
const paper = document.querySelector(".paper");
const tabs = [...document.querySelectorAll(".tabs a")];
const choices = document.querySelector("#choices");
const utilities = window.UTILITIES;
const questions = [...document.querySelectorAll(".questions details")];
const mainTitle = document.title;
let currentPage = "";
let lastControl;

// Keep the baked-in version when GitHub is unavailable or rate limited.
async function updateVersion() {
  try {
    const response = await fetch("https://api.github.com/repos/RaUtsumi/utilitumus/releases/latest", {
      referrerPolicy: "no-referrer",
    });
    if (!response.ok) return;
    const release = await response.json();
    if (/^v\d+\.\d+\.\d+$/.test(release.tag_name)) {
      document.querySelector(".version").textContent = "Версия " + release.tag_name.slice(1);
    }
  } catch {
    // The download link always points to the latest release.
  }
}
updateVersion();

for (const [index, tool] of utilities.entries()) {
  const choice = document.createElement("a");
  choice.href = "#tools/" + tool.id;
  choice.dataset.tool = tool.id;
  const number = document.createElement("span");
  number.textContent = String(index + 1).padStart(2, "0");
  choice.append(number, tool.name);
  choices.append(choice);
}

function markCurrent(elements, current) {
  for (const item of elements) {
    if (item === current) item.setAttribute("aria-current", "page");
    else item.removeAttribute("aria-current");
  }
}

// Each stamp uses the same engraved frame, with a different symbol for the utility.
const symbols = {
  awake: "M3 6h14v8a5 5 0 0 1-5 5H8a5 5 0 0 1-5-5ZM17 8h2a3 3 0 0 1 0 6h-2M7 1v2m6-2v2M3 22h16",
  browser: "M22 12a10 10 0 1 1-20 0 10 10 0 1 1 20 0M2 12h20M12 2q-9 10 0 20 9-10 0-20",
  clipboard: "M8 5H4v17h16V5h-4M8 2h8v5H8zM8 12h8M8 16h6",
  fans: "M15 12a3 3 0 1 1-6 0 3 3 0 1 1 6 0M11 9Q7 1 15 2q4 2-1 7m1 2q8-4 7 4-2 4-7-1m-2 1q4 8-4 7-4-2 1-7m-1-2q-8 4-7-4 2-4 7 1",
  keyboard: "M1 5h22v14H1zM5 9h1m3 0h1m3 0h1m3 0h1M5 12h1m3 0h1m3 0h1m3 0h1M7 16h10",
  load: "M3 18a10 10 0 1 1 18 0H3ZM12 15l5-7M5 12h1m6-6v1m6 5h1",
  mixer: "M4 3v4m0 4v10M12 3v10m0 4v4M20 3v6m0 4v8M1 7h6v4H1zM9 13h6v4H9zM17 9h6v4h-6z",
  mouse: "M5 9a7 7 0 1 1 14 0v6a7 7 0 1 1-14 0zM12 6v4",
  sound: "M8 8H3v8h5l6 5V3zM17 8q4 4 0 8m2-11q7 7 0 14",
  stash: "M8 3h13v13M3 8h13v13H3zM3 12h13",
  voice: "M8 6a4 4 0 1 1 8 0v5a4 4 0 1 1-8 0ZM4 10a8 8 0 1 0 16 0M12 18v4m-4 0h8",
  bots: "M3 8h18v12H3zM12 8V3m-1 0h2M8 12v2m8-2v2M9 17h6M1 12v4m22-4v4",
  speak: "M2 12v2m4-7v10m4-15v20m4-16v12m4-9v6m4-4v2",
};

function selectTool(id) {
  const tool = utilities.find((item) => item.id === id) || utilities[0];
  const index = utilities.indexOf(tool);
  document.querySelector("#plate-number").textContent = "№ " + String(index + 1).padStart(2, "0");
  document.querySelector("#tool-name").textContent = tool.name;
  document.querySelector("#glyph").setAttribute("d", symbols[tool.id]);
  if (!matchMedia("(prefers-reduced-motion: reduce)").matches) {
    document.querySelector(".tool-entry").animate(
      [
        { opacity: 0.35, transform: "translateY(4px)" },
        { opacity: 1, transform: "none" },
      ],
      { duration: 240, easing: "ease-out" },
    );
  }
  document.querySelector("#description").textContent = tool.description;
  markCurrent(choices.children, choices.children[index]);
  markCurrent(
    document.querySelectorAll(".banners button"),
    document.querySelector('.banners [data-tool="' + tool.id + '"]'),
  );
  document.title = tool.name + " · Утилиты — Utilitumus";
}

function showPage() {
  const [page, detail] = location.hash.slice(1).split("/");
  const tab = tabs.find((item) => item.hash === "#" + page);
  const changed = page !== currentPage;
  currentPage = page;
  showTip(null);
  menu.hidden = !!tab;
  folio.hidden = !tab;
  document.querySelector(".scene").classList.toggle("reading", !!tab);
  markCurrent(document.querySelectorAll(".banners button"), null);
  if (!tab) {
    document.title = mainTitle;
    if (changed) lastControl?.focus({ preventScroll: true });
  } else {
    markCurrent(tabs, tab);
    const label = tab.getAttribute("aria-label") || tab.textContent;
    heading.textContent = label;
    document.querySelector("#english").textContent = tab.dataset.label;
    document.title = label + " — Utilitumus";
    for (const section of paper.children) section.hidden = section.dataset.view !== page;
    if (page === "tools") selectTool(detail);
    if (page === "install") {
      const zip = detail === "zip";
      document.querySelector("#terminal").hidden = zip;
      document.querySelector("#zip").hidden = !zip;
      const methods = document.querySelectorAll(".methods a");
      markCurrent(methods, methods[Number(zip)]);
    }
    if (page === "faq") {
      const opened = questions.find((q) => q.dataset.question === detail) || questions[0];
      for (const question of questions) question.open = question === opened;
    }
    if (changed) {
      paper.scrollTop = 0;
      heading.focus({ preventScroll: true });
    }
  }
  if (changed) window.scrollTo(0, 0);
}

// Keep a newly opened answer in view even at the bottom of the window.
const answerObserver = new ResizeObserver(() => {
  const active = questions.find((q) => q.open);
  if (!active || currentPage !== "faq" || paper.scrollHeight <= paper.clientHeight) return;
  const bottom = active.getBoundingClientRect().bottom - paper.getBoundingClientRect().bottom;
  if (bottom > 0) paper.scrollTop += bottom + 8;
});
for (const question of questions) {
  answerObserver.observe(question);
  question.name = "faq";
  question.addEventListener("toggle", () => {
    if (currentPage !== "faq") return;
    const active = questions.find((item) => item.open);
    history.replaceState(null, "", active ? "#faq/" + active.dataset.question : "#faq");
  });
}
document.addEventListener("click", (event) => {
  const control = event.target.closest(".menu a, .banners button");
  if (!control) return;
  if (folio.hidden) lastControl = control;
  if (control.dataset.tool) {
    location.hash = "tools/" + control.dataset.tool;
    window.scrollTo(0, 0);
    paper.scrollTop = 0;
  }
});
window.addEventListener("hashchange", showPage);
const copy = document.querySelector("#copy");
const command = document.querySelector("#command");
const statusLine = document.querySelector("#copy-status");
let resetCopy;
copy.addEventListener("click", async () => {
  clearTimeout(resetCopy);
  copy.textContent = "Скопировать команду";
  statusLine.textContent = "";
  try {
    await navigator.clipboard.writeText(command.textContent);
    copy.textContent = "✓ Команда скопирована";
    resetCopy = setTimeout(() => {
      copy.textContent = "Скопировать команду";
    }, 3000);
  } catch {
    const range = document.createRange();
    range.selectNodeContents(command);
    const selection = window.getSelection();
    selection.removeAllRanges();
    selection.addRange(range);
    statusLine.textContent = "Команда выделена. Нажми ⌘C, чтобы скопировать.";
  }
});
const theme = document.querySelector("#theme");
const preference = matchMedia("(prefers-color-scheme: dark)");
function setTheme(value) {
  document.documentElement.dataset.theme = value;
  theme.textContent = value === "dark" ? "Светлая тема" : "Тёмная тема";
}
function systemTheme() {
  setTheme(preference.matches ? "dark" : "light");
}
systemTheme();
preference.addEventListener("change", systemTheme);
theme.onclick = () => setTheme(document.documentElement.dataset.theme === "dark" ? "light" : "dark");

let activeItem;
function showTip(item) {
  if (activeItem) {
    activeItem.classList.remove("show-tip");
    activeItem.querySelector('[role="tooltip"]').hidden = true;
  }
  activeItem = item;
  if (item) {
    item.classList.add("show-tip");
    item.querySelector('[role="tooltip"]').hidden = false;
  }
}

for (const item of document.querySelectorAll(".menu-item")) {
  const control = item.firstElementChild;
  control.addEventListener("pointerenter", (event) => {
    if (event.pointerType !== "touch") showTip(item);
  });
  control.addEventListener("focus", () => {
    if (control.matches(":focus-visible")) showTip(item);
  });
  const hide = () => {
    if (activeItem === item) showTip(null);
  };
  item.addEventListener("pointerleave", hide);
  control.addEventListener("blur", hide);
  control.addEventListener("click", hide);
}
document.addEventListener("keydown", (event) => {
  if (event.key !== "Escape") return;
  if (activeItem) showTip(null);
  else if (!folio.hidden) location.hash = "home";
});
showPage();
