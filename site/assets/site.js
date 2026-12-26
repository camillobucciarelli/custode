// Language handling, nothing else. The menu is HTML (popover) and works without this script: here the choice is
// remembered and, on the first visit to the root home, the browser's language opens. Loaded in <head> without
// defer, so the redirect runs before the page paints.
(function () {
  var root = document.documentElement, KEY = 'custode-lang';
  function stored() { try { return localStorage.getItem(KEY); } catch (e) { return null; } }
  function store(lang) { try { localStorage.setItem(KEY, lang); } catch (e) { /* private mode: nothing is remembered */ } }

  document.addEventListener('click', function (event) {
    var link = event.target.closest && event.target.closest('.lang-menu a');
    if (link) store(link.hreflang);
  });

  // data-langs is on the root home only: the languages that live in a folder of their own.
  // A visitor who comes from another page of the site already has the language they want.
  if (!root.dataset.langs || document.referrer.indexOf(location.origin + '/') === 0) return;
  var others = root.dataset.langs.split(' '), known = others.concat(root.lang);
  var wanted = stored() || (navigator.languages || [navigator.language || ''])
    .map(function (l) { return l.slice(0, 2).toLowerCase(); })
    .filter(function (l) { return known.indexOf(l) > -1; })[0];
  if (others.indexOf(wanted) > -1) location.replace(wanted + '/index.html' + location.search);
})();
