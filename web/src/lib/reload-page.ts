// Its own module so tests can stand in for a reload, which jsdom cannot do.
export function reloadPage(): void {
  window.location.reload();
}
