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
    const headings = [...content.querySelectorAll(
      "h1, h2, h3, h4, h5, h6, [data-cjdoc-toc-role='member'], [data-cjdoc-toc-role='entry']")].filter(heading => {
      const role = heading.dataset.cjdocTocRole;
      if (role === "member") return true;
      if (role === "entry") return Boolean(heading.id) && !heading.closest("details");
      if (heading.closest("[data-cjdoc-member]")) return false;
      if (heading.closest("details")) return false;
      return (role === "api-root" || role === "api" || role === "group" ||
        role === "overload" || heading.tagName === "H2" || heading.tagName === "H3");
    });
    const usedIds = new Set(Array.from(all("[id]"), node => node.id));
    const reserveId = base => {
      let id = base;
      let suffix = 2;
      while (usedIds.has(id)) { id = base + "-" + suffix; suffix += 1; }
      usedIds.add(id);
      return id;
    };
    const ensureId = (heading, index) => {
      if (heading.id) return;
      const base = (heading.textContent || "").toLowerCase().replace(/[^a-z0-9]+/g, "-")
        .replace(/^-+|-+$/g, "") || "section-" + index;
      heading.id = reserveId(base);
    };
    const headingLabel = heading => {
      const name = (heading.dataset.cjdocTocLabel || heading.textContent || "").trim().replace(/\\s+/g, " ");
      if (heading.dataset.cjdocTocRole !== "overload") return name;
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
    const targetId = heading => {
      if (heading.dataset.cjdocTocRole === "member") {
        const member = heading.closest("details.cj-member");
        if (member && member.id) return member.id;
      }
      return heading.id;
    };
    const itemClass = heading => {
      const role = heading.dataset.cjdocTocRole;
      if (role === "member") return "cj-toc__item cj-toc__item--member";
      if (role === "entry") return "cj-toc__item cj-toc__item--entry";
      if (role === "group") return "cj-toc__item cj-toc__item--group";
      if (role === "api-root" || role === "api") return "cj-toc__item cj-toc__item--api";
      return "cj-toc__item";
    };
    const depthOf = heading => {
      const parent = parentOf.get(heading);
      if (parent) return depthOf(parent) + 1;
      const role = heading.dataset.cjdocTocRole;
      if (role === "member" || role === "entry") return Number(heading.dataset.cjdocTocDepth || 3);
      return Number(heading.tagName.slice(1));
    };
    const createLink = heading => {
      const id = targetId(heading);
      const entry = heading.dataset.cjdocTocRole === "entry";
      const link = element("a", "cj-toc__link", entry ? undefined : headingLabel(heading));
      if (entry) appendEntryLabel(link, heading);
      link.setAttribute("href", "#" + id);
      link.dataset.tocTarget = id;
      return link;
    };
    const updateDisclosure = (control, expanded) => {
      control.button.setAttribute("aria-expanded", String(expanded));
      control.button.setAttribute("aria-label",
        (expanded ? text("Collapse ", "收起 ") : text("Expand ", "展开 ")) + control.link.textContent);
      control.children.hidden = !expanded;
    };
    const setExpanded = (heading, expanded) => {
      const disclosure = disclosures.get(heading);
      if (!disclosure || disclosure.expanded === expanded) return;
      disclosure.expanded = expanded;
      for (const control of disclosure.controls) updateDisclosure(control, expanded);
    };
    for (let index = 0; index < headings.length; index += 1) ensureId(headings[index], index);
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
    const ungroupedDeclarations = document.getElementById("declarations");
    const parentOf = new Map();
    let section = null;
    let firstAuthoredGroup = null;
    for (const heading of headings) {
      const role = heading.dataset.cjdocTocRole;
      let parent = null;
      if (role === "group") {
        parent = authoredGroup(heading);
        if (!parent && heading.matches("[data-cjdoc-declaration-group] > h2")) {
          if (!firstAuthoredGroup) firstAuthoredGroup = heading;
        } else if (!parent && heading.matches(".cj-decl-group > h3") &&
            headingSet.has(ungroupedDeclarations)) {
          parent = ungroupedDeclarations;
        }
      } else if (role === "overload" || role === "member") {
        parent = overloadGroup(heading) || memberGroup(heading) || authoredGroup(heading) || section;
      } else if (role === "entry") {
        parent = entryGroup(heading) || section;
      }
      if (parent) parentOf.set(heading, parent);
      if (role === "api-root" || role === "api" || role === "group") section = heading;
    }
    const disclosures = new Map();
    for (const heading of new Set(parentOf.values())) {
      const isAuthored = heading.matches("[data-cjdoc-declaration-group] > h2");
      disclosures.set(heading, {
        expanded: heading.dataset.cjdocTocRole !== "overload" &&
          (!isAuthored || heading === firstAuthoredGroup),
        controls: []
      });
    }
    const linksByTarget = new Map();
    const views = [tocList, mobileList].filter(Boolean);
    const buildOutline = (list, view) => {
      const childLists = new Map();
      const rows = [];
      for (let index = 0; index < headings.length; index += 1) {
        const heading = headings[index];
        const item = element("li", itemClass(heading));
        item.dataset.depth = String(depthOf(heading));
        const link = createLink(heading);
        const disclosure = disclosures.get(heading);
        let control;
        if (disclosure) {
          const children = element("ol", "cj-toc__children");
          children.id = reserveId("cjdoc-toc-children-" + view + "-" + index);
          const button = element("button", "cj-toc__toggle");
          button.type = "button";
          button.setAttribute("aria-controls", children.id);
          control = {button, children, link};
          disclosure.controls.push(control);
          updateDisclosure(control, disclosure.expanded);
          button.addEventListener("click", () => {
            setExpanded(heading, !disclosure.expanded);
            setActive(currentTarget);
          });
          const row = element("div", "cj-toc__row");
          row.append(link, button);
          item.append(row, children);
          childLists.set(heading, children);
        } else {
          item.append(link);
        }
        (childLists.get(parentOf.get(heading)) || list).append(item);
        const target = link.dataset.tocTarget;
        const links = linksByTarget.get(target);
        if (links) links.push(link); else linksByTarget.set(target, [link]);
        rows.push({heading, item, link, control});
      }
      return rows;
    };
    const outline = views.map(buildOutline);
    toc.hidden = headings.length === 0;
    if (mobileToc) mobileToc.hidden = headings.length === 0;
    layout?.classList.toggle("cj-layout--with-toc", !toc.hidden);
    if (!headings.length) return;
    const byTarget = new Map(headings.map(heading => [targetId(heading), heading]));
    let currentTarget = null;
    let activeLinks = [];
    const setActive = target => {
      currentTarget = target;
      let heading = byTarget.get(target);
      for (let parent = parentOf.get(heading); parent; parent = parentOf.get(parent)) {
        if (!disclosures.get(parent).expanded) heading = parent;
      }
      const next = heading ? linksByTarget.get(targetId(heading)) : [];
      if (next === activeLinks) return;
      for (const link of activeLinks) {
        link.classList.remove("cj-toc__link--active");
        link.removeAttribute("aria-current");
      }
      for (const link of next) {
        link.classList.add("cj-toc__link--active");
        link.setAttribute("aria-current", "location");
      }
      activeLinks = next;
    };
    let clickedTarget = null;
    let releaseTimer = 0;
    const releaseClick = () => {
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
      const visible = headings.filter(heading => !heading.closest("[hidden]"));
      const visibleIds = new Set(visible.map(targetId));
      const activeList = mobileOutline.matches && mobileList || tocList;
      for (const {heading, item, link, control} of outline[views.indexOf(activeList)]) {
        const hidden = !visibleIds.has(link.dataset.tocTarget);
        if (item.hidden !== hidden) item.hidden = hidden;
        const role = heading.dataset.cjdocTocRole;
        if (role !== "member" && role !== "entry") {
          const label = headingLabel(heading);
          if (link.textContent !== label) {
            link.textContent = label;
            if (control) updateDisclosure(control, disclosures.get(heading).expanded);
          }
        }
      }
      if (!visibleIds.has(currentTarget) && visible.length) setActive(targetId(visible[0]));
      toc.hidden = visible.length === 0;
      if (mobileToc) mobileToc.hidden = visible.length === 0;
      layout?.classList.toggle("cj-layout--with-toc", !toc.hidden);
    };
    mobileOutline.addEventListener("change", syncTocVisibility);
    return syncHash;
  };

"""
