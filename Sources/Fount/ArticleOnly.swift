import Foundation

/// Hides what surrounds an article (header, navigation, sidebars, footer) on its original web page. The article
/// isn't extracted or redrawn: its elements and styles are left alone, so code blocks keep the site's own look.
/// A page whose article can't be told with confidence is shown as it is.
@MainActor
enum ArticleOnly {
    private static let enabledKey = "articleOnly"

    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    /// The user script, starting in the current setting. Runs in its own content world.
    static var userScript: String { script + "\nfountArticleOnly.set(\(isEnabled));" }

    /// Applies the current setting to the page already shown.
    static var updateScript: String { "globalThis.fountArticleOnly?.set(\(isEnabled));" }

    /// Only elements outside the article get the `data-fount-outside` attribute, which a constructed style sheet
    /// (exempt from the page's content security policy) hides:
    /// - "gone" removes the element from the layout.
    /// - "blank" keeps its space, for a sidebar whose removal would change the article's width, such as a grid
    ///   column the article would otherwise move into.
    ///
    /// The article's width and the look of its code blocks are compared before and after, and everything is
    /// undone if they differ.
    nonisolated static let script = """
        globalThis.fountArticleOnly = (() => {
          const MARK = "data-fount-outside";
          const SCROLL = "data-fount-scroll";
          const sheet = new CSSStyleSheet();
          sheet.replaceSync(`[${MARK}="gone"] { display: none !important; }
            [${MARK}="blank"], [${MARK}="blank"] * { visibility: hidden !important; }
            [${SCROLL}] { overflow-y: visible !important; }`);

          const MIN_TEXT = 200;
          const BOILERPLATE = "nav, aside, footer, [role=navigation], [role=complementary], [role=contentinfo]";
          // Containers of the article's text on sites that use neither <article> nor <main>
          const BODIES = "[itemprop~=articleBody], .entry-content, .post-content, .article-body";

          let enabled = false;
          let content = null;
          let status = "off";
          let address = "";
          let clicked = false;  // since the page was opened: what appears from then on may be a dialog or an image viewer
          let searchUntil = 0;
          let timer = 0;

          const squash = (text) => (text || "").replace(/\\s+/g, "").toLowerCase();
          const visible = (el) => el.checkVisibility() && el.getBoundingClientRect().height > 0;
          const outermost = (list) => list.filter((el) => !list.some((other) => other !== el && other.contains(el)));

          /// The length of an element's visible text, in total and outside links.
          const textOf = (el) => {
            const total = squash(el.innerText).length;
            let links = 0;
            // The innerText of an element that isn't shown is all its text, so leave those out.
            for (const a of el.querySelectorAll("a")) if (a.checkVisibility()) links += squash(a.innerText).length;
            return { total, plain: total - links };
          };
          const isProse = (text) => text.plain >= MIN_TEXT && text.plain >= text.total / 2;

          const findContent = () => {
            const pick = (selector) => outermost([...document.querySelectorAll(selector)]
              .filter((el) => !el.parentElement?.closest(BOILERPLATE) && visible(el)));
            const page = textOf(document.body).plain;

            // Cards of related articles are <article> too, but short. Several long ones make a list of posts.
            const articles = pick("article, [role=article]").map((el) => ({ el, text: textOf(el) }))
              .sort((a, b) => b.text.plain - a.text.plain);
            const [first, second] = articles;
            if (second && isProse(second.text) && second.text.plain * 3 > first.text.plain) return null;
            if (first && isProse(first.text) && first.text.plain * 3 >= page) return first.el;

            for (const selector of [BODIES, "main, [role=main]"]) {
              const found = pick(selector);
              if (found.length !== 1) continue;
              const text = textOf(found[0]);
              // These may hold the text alone; a title that can't be found would disappear.
              if (isProse(text) && text.plain * 3 >= page && findHeading()) return found[0];
            }
            return null;
          };

          /// The heading that gives the article's title: the one matching the most of the page's title, and at least
          /// half of it, so that the site's name isn't taken for it.
          const findHeading = () => {
            let best = null;
            let length = 0;
            const titles = [document.title, document.querySelector("meta[property='og:title']")?.content].map(squash);
            for (const el of document.querySelectorAll("h1, h2, h3")) {
              const text = squash(el.innerText);
              if (text.length > length && visible(el)
                && titles.some((title) => title.includes(text) && text.length * 2 >= title.length)) {
                best = el;
                length = text.length;
              }
            }
            return best;
          };

          /// Everything outside the kept elements, as the topmost elements that contain none of them.
          const outside = (kept) => {
            // What isn't shown yet, such as a dialog, has to be able to appear later. Descendants are checked too:
            // an element without a box of its own (display: contents) can still show something.
            const shown = (el) => el.getBoundingClientRect().height > 0
              && el.checkVisibility({ opacityProperty: true, visibilityProperty: true });
            const found = [];
            const walk = (parent) => {
              for (const el of parent.children) {
                if (kept.includes(el)) continue;
                if (kept.some((k) => el.contains(k))) walk(el);
                else if (shown(el) || [...el.querySelectorAll("*")].some(shown)) found.push(el);
              }
            };
            walk(document.body);
            return found;
          };

          const width = (el) => el.getBoundingClientRect().width;
          /// What must stay the same: the size, font and colors of the article's code blocks, tokens included.
          const codeLook = (article) => JSON.stringify([...article.querySelectorAll("pre")].slice(0, 40).map((pre) => {
            const box = pre.getBoundingClientRect();
            return [Math.round(box.width), Math.round(box.height),
              ...[pre, ...[...pre.querySelectorAll("*")].slice(0, 40)].map((el) => {
                const style = getComputedStyle(el);
                return [style.color, style.backgroundColor, style.font, style.whiteSpace, style.display].join();
              })];
          }));

          const clear = () => {
            for (const el of document.querySelectorAll(`[${MARK}]`)) el.removeAttribute(MARK);
            for (const el of document.querySelectorAll(`[${SCROLL}]`)) el.removeAttribute(SCROLL);
          };

          /// A dialog often locks the page's scrolling while it is up. With the dialog hidden there would be no way to
          /// close it, so the page is unlocked, unless the article scrolls in an element of its own.
          const unlockScrolling = (article) => {
            const roots = [document.documentElement, document.body];
            for (let el = article; el && !roots.includes(el); el = el.parentElement) {
              if (/auto|scroll/.test(getComputedStyle(el).overflowY) && el.scrollHeight > el.clientHeight) return;
            }
            for (const root of roots) {
              if (/hidden|clip/.test(getComputedStyle(root).overflowY)) root.setAttribute(SCROLL, "");
            }
          };

          const hideOutside = (article) => {
            const heading = findHeading();
            const kept = heading && !article.contains(heading) ? [article, heading] : [article];
            const others = outside(kept);
            const before = kept.map(width);
            const look = codeLook(article);
            unlockScrolling(article);
            const sameWidth = () => kept.every((el, i) => Math.abs(width(el) - before[i]) < 1);

            for (const el of others) el.setAttribute(MARK, "gone");
            if (!sameWidth()) {
              for (const el of others) el.setAttribute(MARK, "blank");
              for (const el of others) {
                el.setAttribute(MARK, "gone");
                if (!sameWidth()) el.setAttribute(MARK, "blank");
              }
            }
            if (sameWidth() && codeLook(article) === look) return true;
            clear();
            return false;
          };

          const update = () => {
            clearTimeout(timer);
            timer = 0;
            if (!document.body) return;
            const anchor = content?.isConnected ? content : null;
            const top = anchor?.getBoundingClientRect().top;
            const scrolled = window.scrollY > 0;

            clear();
            content = null;
            status = "off";
            if (enabled) {
              if (!document.adoptedStyleSheets.includes(sheet)) {
                document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
              }
              content = findContent();
              status = !content ? "not found" : hideOutside(content) ? "applied" : "undone";
            }
            // Keep the reader's place when what is above the article goes or comes back.
            if (anchor && scrolled) window.scrollBy({ top: anchor.getBoundingClientRect().top - top, behavior: "instant" });
          };
          const schedule = (delay) => { if (!timer) timer = setTimeout(update, delay); };

          const pageAddress = () => location.origin + location.pathname + location.search;
          const opened = () => {
            address = pageAddress();
            clicked = false;
            searchUntil = Date.now() + 10000;
          };

          /// Whether something may have appeared outside the article: elements added, or a dialog shown that was
          /// in the page all along.
          const appeared = ({ type, target, addedNodes }) => {
            if (content.contains(target) || target.closest?.(`[${MARK}]`)) return false;
            return type === "childList" ? addedNodes.length > 0 : !target.contains(content);
          };

          new MutationObserver((records) => {
            if (!enabled) return;
            // Sites such as Zenn move between articles without loading a page.
            if (address !== pageAddress()) {
              opened();
              schedule(100);
            } else if (!content?.isConnected) {
              if (content || Date.now() < searchUntil) schedule(300);
            } else if (status === "applied" && !clicked) {
              if (records.some(appeared)) schedule(300);
              // The lock can come after the dialog, on the page's root alone.
              else if (records.some(({ target }) => target.contains(document.body))) unlockScrolling(content);
            }
          }).observe(document, {
            childList: true, subtree: true, attributes: true, attributeFilter: ["class", "style", "open", "hidden"],
          });

          window.addEventListener("click", () => { clicked = true; }, true);
          // Another width can bring another layout, in which other elements stand beside the article.
          window.addEventListener("resize", () => { if (enabled) schedule(150); });
          window.addEventListener("load", () => {
            searchUntil = Date.now() + 10000;
            if (enabled) update();
          });

          return {
            set(on) {
              enabled = on;
              opened();
              update();
              return status;
            },
            get status() { return status; },
            get content() { return content; },
          };
        })();
        """
}
