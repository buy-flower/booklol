for (const cover of document.querySelectorAll("[data-cover]")) {
  const showCover = () => { cover.dataset.loaded = String(cover.naturalWidth > 1); };
  cover.addEventListener("load", showCover);
  cover.addEventListener("error", showCover);
  if (cover.complete) showCover();
}
