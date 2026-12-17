const dialog = document.querySelector("dialog");
const list = document.querySelector("#choices");
const heading = document.querySelector("#heading");
const utilities = window.UTILITIES;

function selectTool(id) {
  const tool = utilities.find((item) => item.id === id);
  document.querySelector("#tool-name").textContent = tool.name;
  document.querySelector("#description").textContent = tool.description;
  for (const choice of list.children) {
    choice.setAttribute("aria-pressed", choice.dataset.tool === id);
  }
}

for (const tool of utilities) {
  const button = document.createElement("button");
  button.textContent = tool.name;
  button.dataset.tool = tool.id;
  list.append(button);
}

function showPage(page, tool) {
  heading.textContent = document
    .querySelector('main [data-page="' + page + '"]')
    .firstChild.textContent.trim();
  for (const section of dialog.querySelectorAll("section")) {
    section.hidden = section.id !== page;
  }
  if (page === "tools") selectTool(tool || utilities[0].id);
  if (!dialog.open) dialog.showModal();
  document.querySelector("#close").focus();
  dialog.querySelector(".content").scrollTop = 0;
}

document.addEventListener("click", (event) => {
  const item = event.target.closest("[data-page], [data-tool]");
  if (!item) return;
  if (list.contains(item)) selectTool(item.dataset.tool);
  else showPage(item.dataset.page || "tools", item.dataset.tool);
});

document.querySelector("#close").onclick = () => dialog.close();
dialog.addEventListener("click", (event) => {
  if (event.target === dialog) dialog.close();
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
  if (event.key === "Escape" && activeItem) showTip(null);
});
