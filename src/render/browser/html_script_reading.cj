protected package cjdoc.render.browser

// Start the shared Reader scope with DOM primitives and the on-page outline.
// Explicit navigation reveals the destination's ancestors. Scroll tracking
// only updates the active link and never changes disclosure state.
// Settings, copy and member filtering share this scope.
internal let HTML_READING_OUTLINE_SCRIPT = """
(() => {
  const isChinese = (document.documentElement.lang || "").toLowerCase().startsWith("zh");
  const text = (english, chinese) => isChinese ? chinese : english;
  const find = selector => document.querySelector(selector);
  const all = selector => document.querySelectorAll(selector);
  const element = (tag, className, caption) => {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (caption !== undefined) node.textContent = caption;
    return node;
  };
  const attrs = (node, attributes) => {
    for (const [key, value] of Object.entries(attributes)) node.setAttribute(key, value);
    return node;
  };
  const svg = (tag, attributes) => attrs(document.createElementNS("http://www.w3.org/2000/svg", tag), attributes);
  const icon = () => svg("svg", {class: "cj-icon", viewBox: "0 0 24 24",
    fill: "none", stroke: "currentColor", "stroke-width": "1.8", "aria-hidden": "true"});

  const CLICK_RELEASE_EVENTS = ["wheel", "touchstart", "keydown"];
  let syncTocVisibility = () => {};
  const initToc = () => {
    const toc = find("[data-cjdoc-toc]");
    const content = find("[data-cjdoc-content]");
    if (!toc || !content) return;
    const layout = toc.closest(".cj-layout");
    const tocList = toc.querySelector("ol");
    const mobileToc = find("[data-cjdoc-mobile-toc]");
    const mobileList = mobileToc && mobileToc.querySelector("ol");
    if (!tocList) return;
    const mobileOutline = window.matchMedia("(max-width: 1180px)");
    const roleOf = heading => heading.dataset.cjdocTocRole;
    const sectionRole = role => role === "api-root" || role === "api" || role === "group";
    const headings = [...content.querySelectorAll(
      "h1, h2, h3, h4, h5, h6, [data-cjdoc-toc-role='member'], [data-cjdoc-toc-role='entry']")].filter(heading => {
      const role = roleOf(heading);
      if (role === "member") return true;
      if (heading.closest("details")) return false;
      if (role === "entry") return Boolean(heading.id);
      return !heading.closest("[data-cjdoc-member]") &&
        (sectionRole(role) || role === "overload" || heading.tagName === "H2" || heading.tagName === "H3");
    });
    const reserveId = base => {
      let id = base;
      for (let n = 2; document.getElementById(id); n++) id = base + "-" + n;
      return id;
    };
    for (const [i, heading] of headings.entries()) {
      if (heading.id) continue;
      const base = heading.textContent.toLowerCase().replace(/[^a-z0-9]+/g, "-")
        .replace(/^-+|-+$/g, "") || "section-" + i;
      heading.id = reserveId(base);
    }
    const headingLabel = heading => {
      const name = (heading.dataset.cjdocTocLabel || heading.textContent).trim().replace(/\\s+/g, " ");
      if (roleOf(heading) !== "overload") return name;
      const count = heading.querySelector("[data-cjdoc-overload-count]")?.textContent.trim();
      return count ? name + text(" (" + count + ")", "（" + count + "）") : name;
    };
    // Reuse the primary label's breaks without copying links, badges or markup.
    const appendEntryLabel = (link, entry) => {
      const code = entry.querySelector("a[data-cjdoc-api-link] > code");
      if (!code) return;
      for (const child of code.childNodes) {
        if (child.nodeType === Node.TEXT_NODE) link.append(child.data);
        else if (child.nodeName === "WBR") link.append(element("wbr"));
      }
    };
    // Insert safe break hints after signature delimiters so narrow TOC columns
    // wrap between tokens instead of splitting type names mid-word.
    const appendBreakableLabel = (link, label) => {
      let start = 0;
      for (let i = 0; i < label.length; i++) {
        const ch = label[i];
        const next = label[i + 1];
        if (ch === "," || ch === "." || ((ch === "(" || ch === "<") && next && next !== ")" && next !== ">")) {
          link.append(document.createTextNode(label.slice(start, i + 1)));
          link.append(element("wbr"));
          start = i + 1;
        }
      }
      if (start < label.length) link.append(document.createTextNode(label.slice(start)));
    };
    const targetId = heading => roleOf(heading) === "member"
      ? heading.closest("details.cj-member")?.id || heading.id : heading.id;
    const depthOf = heading => {
      const parent = parentOf.get(heading);
      if (parent) return depthOf(parent) + 1;
      const role = roleOf(heading);
      if (role === "member" || role === "entry") return Number(heading.dataset.cjdocTocDepth || 3);
      return Number(heading.tagName.slice(1));
    };
    const createLink = heading => {
      const id = targetId(heading);
      const role = roleOf(heading);
      const entry = role === "entry";
      const codeLike = role === "member" || role === "api" || role === "api-root" || role === "overload";
      const link = element("a", "cj-toc__link", (entry || codeLike) ? undefined : headingLabel(heading));
      if (entry) appendEntryLabel(link, heading);
      else if (codeLike) appendBreakableLabel(link, headingLabel(heading));
      link.setAttribute("href", "#" + id);
      link.dataset.tocTarget = id;
      return link;
    };
    const updateDisclosure = ({button, children, link}, expanded) => {
      button.setAttribute("aria-expanded", String(expanded));
      button.setAttribute("aria-label",
        (expanded ? text("Collapse ", "收起 ") : text("Expand ", "展开 ")) + link.textContent);
      children.hidden = !expanded;
    };
    const headingSet = new Set(headings);
    const containerHeading = (heading, containerSelector, titleSelector) => {
      const title = heading.closest(containerSelector)?.querySelector(titleSelector);
      return title !== heading && headingSet.has(title) ? title : null;
    };
    const authoredGroup = heading =>
      containerHeading(heading, "[data-cjdoc-declaration-group]", ":scope > h2");
    const memberGroup = heading =>
      containerHeading(heading, "[data-cjdoc-member-group]", "[data-cjdoc-toc-role='group']");
    const overloadGroup = heading =>
      containerHeading(heading, "[data-cjdoc-overload-group]", ":scope > [data-cjdoc-toc-role='overload']");
    const entryGroup = heading =>
      containerHeading(heading, ".cj-decl-group", ":scope > [data-cjdoc-toc-role='group']") ||
      authoredGroup(heading);
    const parentOf = new Map();
    const authoredHeading = "[data-cjdoc-declaration-group] > h2";
    const ungrouped = document.getElementById("declarations");
    let section = null;
    let firstAuthoredGroup = null;
    for (const heading of headings) {
      const role = roleOf(heading);
      let parent = null;
      if (role === "group") {
        parent = authoredGroup(heading);
        if (!parent && heading.matches(authoredHeading)) firstAuthoredGroup ??= heading;
        else if (!parent && headingSet.has(ungrouped) && heading.matches(".cj-decl-group > h3")) parent = ungrouped;
      } else if (role === "overload" || role === "member") {
        parent = overloadGroup(heading) || memberGroup(heading) || authoredGroup(heading) || section;
      } else if (role === "entry") {
        parent = entryGroup(heading) || section;
      }
      if (parent) parentOf.set(heading, parent);
      if (sectionRole(role)) section = heading;
    }
    const expanded = new Map();
    for (const heading of parentOf.values()) {
      if (expanded.has(heading)) continue;
      expanded.set(heading, roleOf(heading) !== "overload" &&
        (!heading.matches(authoredHeading) || heading === firstAuthoredGroup));
    }
    const views = mobileList ? [tocList, mobileList] : [tocList];
    const outlines = views.map((list, view) => {
      const rows = new Map();
      for (const [index, heading] of headings.entries()) {
        const role = roleOf(heading);
        const item = element("li", "cj-toc__item");
        if (role && role !== "overload") item.classList.add("cj-toc__item--" + (role === "api-root" ? "api" : role));
        item.dataset.depth = String(depthOf(heading));
        const link = createLink(heading);
        const row = {item, link};
        if (expanded.has(heading)) {
          const children = element("ol", "cj-toc__children");
          children.id = reserveId("cjdoc-toc-children-" + view + "-" + index);
          const button = element("button", "cj-toc__toggle");
          attrs(button, {type: "button", "aria-controls": children.id});
          row.button = button;
          row.children = children;
          updateDisclosure(row, expanded.get(heading));
          button.addEventListener("click", () => {
            setExpanded(heading, !expanded.get(heading));
            setActive(currentTarget);
          });
          const label = element("div", "cj-toc__row");
          label.append(link, button);
          item.append(label, children);
        } else {
          item.append(link);
        }
        (rows.get(parentOf.get(heading))?.children || list).append(item);
        rows.set(heading, row);
      }
      return rows;
    });
    const setExpanded = (heading, open) => {
      if (!expanded.has(heading) || expanded.get(heading) === open) return;
      expanded.set(heading, open);
      for (const rows of outlines) updateDisclosure(rows.get(heading), open);
    };
    const showOutline = show => {
      toc.hidden = !show;
      if (mobileToc) mobileToc.hidden = !show;
      layout?.classList.toggle("cj-layout--with-toc", show);
    };
    showOutline(headings.length > 0);
    if (!headings.length) return;
    const byTarget = new Map(headings.map(heading => [targetId(heading), heading]));
    let currentTarget = null;
    let activeHeading;
    const setCurrent = (link, current) => {
      if (!link) return;
      link.classList.toggle("cj-toc__link--active", current);
      if (current) link.setAttribute("aria-current", "location");
      else link.removeAttribute("aria-current");
    };
    const setActive = target => {
      currentTarget = target;
      let heading = byTarget.get(target);
      for (let parent = parentOf.get(heading); parent; parent = parentOf.get(parent)) {
        if (!expanded.get(parent)) heading = parent;
      }
      if (heading === activeHeading) return;
      for (const rows of outlines) {
        setCurrent(rows.get(activeHeading)?.link, false);
        setCurrent(rows.get(heading)?.link, true);
      }
      activeHeading = heading;
    };
    let clickedTarget = null;
    let releaseTimer = 0;
    const releaseClick = event => {
      // Keyboard disclosure can move the page through focus and layout, not reader scrolling.
      if (event?.type === "keydown" && (event.key === "Enter" || event.key === " ") &&
          event.target?.closest?.(".cj-toc__toggle, [data-cjdoc-mobile-toc] > summary")) {
        return;
      }
      clickedTarget = null;
      if (releaseTimer) { clearTimeout(releaseTimer); releaseTimer = 0; }
      for (const type of CLICK_RELEASE_EVENTS) {
        window.removeEventListener(type, releaseClick, true);
      }
    };
    const lockActive = target => {
      clickedTarget = target;
      setActive(target);
      for (const type of CLICK_RELEASE_EVENTS) {
        window.addEventListener(type, releaseClick, {capture: true, passive: true});
      }
      if (releaseTimer) clearTimeout(releaseTimer);
      releaseTimer = setTimeout(releaseClick, 2500);
    };
    for (const list of views) {
      list.addEventListener("click", event => {
        const link = event.target?.closest?.("a[data-toc-target]");
        if (link) lockActive(link.dataset.tocTarget);
      });
    }
    if ("IntersectionObserver" in window) {
      const observer = new IntersectionObserver(entries => {
        if (clickedTarget !== null) return;
        for (const entry of entries) {
          if (entry.isIntersecting && !entry.target.closest("[hidden]")) setActive(targetId(entry.target));
        }
      }, {rootMargin: "-18% 0px -68% 0px", threshold: 0});
      for (const heading of headings) observer.observe(heading);
    }
    setActive(targetId(headings[0]));
    const syncHash = () => {
      if (!window.location.hash || window.location.hash.length <= 1) return;
      let id = window.location.hash.slice(1);
      try { id = decodeURIComponent(id); } catch (_) { /* keep raw */ }
      const anchor = document.getElementById(id);
      const alias = anchor?.dataset.cjdocTocAlias;
      const destination = alias ? document.getElementById(alias) : anchor;
      const heading = byTarget.get(alias || id) || (destination && content.contains(destination) &&
        (containerHeading(destination, "details.cj-member", ":scope > summary") || entryGroup(destination)));
      if (!heading) return;
      if (alias) setExpanded(heading, true);
      for (let parent = parentOf.get(heading); parent; parent = parentOf.get(parent)) {
        setExpanded(parent, true);
      }
      lockActive(targetId(heading));
    };
    syncHash();
    window.addEventListener("hashchange", syncHash);
    syncTocVisibility = () => {
      let firstVisible;
      const rows = outlines[mobileList && mobileOutline.matches ? 1 : 0];
      for (const [heading, row] of rows) {
        const hidden = Boolean(heading.closest("[hidden]"));
        if (!hidden) firstVisible ??= heading;
        if (row.item.hidden !== hidden) row.item.hidden = hidden;
        const role = roleOf(heading);
        if (role !== "member" && role !== "entry") {
          const label = headingLabel(heading);
          if (row.link.textContent !== label) {
            row.link.textContent = label;
            if (row.button) updateDisclosure(row, expanded.get(heading));
          }
        }
      }
      const current = byTarget.get(currentTarget);
      if (firstVisible && (!current || current.closest("[hidden]"))) setActive(targetId(firstVisible));
      showOutline(Boolean(firstVisible));
    };
    mobileOutline.addEventListener("change", syncTocVisibility);
    return syncHash;
  };

"""
