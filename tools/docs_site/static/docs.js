// Contents open on wide screens, collapsible on narrow ones; the current section is marked
// in the contents; code blocks get a copy button.
(() => {
	const toc = document.querySelector(".toc");
	const wide = window.matchMedia("(min-width: 901px)");
	if (toc) {
		const sync = () => { toc.open = wide.matches; };
		sync();
		wide.addEventListener("change", sync);

		const links = new Map();
		for (const a of toc.querySelectorAll("a[href^='#']")) {
			links.set(decodeURIComponent(a.hash.slice(1)), a);
		}
		const headings = [...document.querySelectorAll(".content h2[id], .content h3[id]")]
			.filter(h => links.has(h.id));
		let active = null;
		const update = () => {
			let current = headings[0];
			for (const h of headings) {
				if (h.getBoundingClientRect().top > 120) break;
				current = h;
			}
			const a = current && links.get(current.id);
			if (a === active) return;
			active?.classList.remove("is-active");
			active = a;
			if (!a) return;
			a.classList.add("is-active");
			// keep the active entry visible inside the scrolling contents (only the sticky sidebar)
			if (!wide.matches || !toc.open) return;
			const box = toc.getBoundingClientRect(), r = a.getBoundingClientRect();
			if (r.top < box.top || r.bottom > box.bottom) {
				toc.scrollTop += r.top - box.top - box.height / 3;
			}
		};
		let queued = false;
		window.addEventListener("scroll", () => {
			if (queued) return;
			queued = true;
			requestAnimationFrame(() => { queued = false; update(); });
		}, { passive: true });
		update();
	}

	// Page menu: always open on wide screens, a closed dropdown on phones.
	const navMenu = document.querySelector(".nav-menu");
	if (navMenu) {
		const phone = window.matchMedia("(max-width: 640px)");
		const sync = () => { navMenu.open = !phone.matches; };
		sync();
		phone.addEventListener("change", sync);
		navMenu.querySelector("summary").addEventListener("click", e => {
			if (!phone.matches) e.preventDefault();
		});

		// On phones, once the header card is scrolled past, the menu floats as an icon button.
		const card = navMenu.closest(".site-nav");
		let floating = false;
		const setFloating = on => {
			if (on === floating) return;
			floating = on;
			card.style.minHeight = on ? `${card.offsetHeight}px` : "";
			navMenu.classList.toggle("is-floating", on);
			navMenu.open = false;
		};
		new IntersectionObserver(([entry]) => {
			setFloating(phone.matches && !entry.isIntersecting && entry.boundingClientRect.top < 0);
		}).observe(card);
		phone.addEventListener("change", () => { if (!phone.matches) setFloating(false); sync(); });
		// a floating menu closes on a tap elsewhere or Escape
		document.addEventListener("click", e => {
			if (floating && navMenu.open && !navMenu.contains(e.target)) navMenu.open = false;
		});
		document.addEventListener("keydown", e => {
			if (floating && navMenu.open && e.key === "Escape") navMenu.open = false;
		});
	}

	// Back to top: shown once scrolled down; scrolls to the top and clears the #section hash.
	const toTop = document.getElementById("to-top");
	if (toTop) {
		const reduceMotion = window.matchMedia("(prefers-reduced-motion: reduce)");
		const update = () => toTop.classList.toggle("is-visible", window.scrollY > 400);
		window.addEventListener("scroll", update, { passive: true });
		update();
		toTop.addEventListener("click", e => {
			e.preventDefault();
			window.scrollTo({ top: 0, behavior: reduceMotion.matches ? "auto" : "smooth" });
			history.replaceState(null, "", location.pathname + location.search);
		});
	}

	if (navigator.clipboard) {
		for (const block of document.querySelectorAll(".codeblock")) {
			const button = document.createElement("button");
			button.type = "button";
			button.className = "code-copy";
			button.textContent = "copy";
			button.addEventListener("click", async () => {
				await navigator.clipboard.writeText(block.querySelector("pre").innerText);
				button.textContent = "copied";
				button.classList.add("is-done");
				setTimeout(() => { button.textContent = "copy"; button.classList.remove("is-done"); }, 1400);
			});
			block.appendChild(button);
		}
	}

	// Benchmark descriptions: one tooltip, fixed to the viewport so scrolling tables do not clip it.
	const rows = document.querySelectorAll("tr[data-tip]");
	if (rows.length) {
		const tip = document.createElement("div");
		tip.className = "bench-tip";
		tip.setAttribute("role", "tooltip");
		document.body.appendChild(tip);
		const show = (row) => {
			tip.textContent = row.dataset.tip;
			tip.classList.add("is-shown");
			const r = row.getBoundingClientRect();
			const w = tip.offsetWidth, h = tip.offsetHeight;
			const left = Math.min(Math.max(8, r.left + 12), window.innerWidth - w - 8);
			const top = r.bottom + 6 + h > window.innerHeight ? r.top - h - 6 : r.bottom + 6;
			tip.style.left = left + "px";
			tip.style.top = top + "px";
		};
		const hide = () => tip.classList.remove("is-shown");
		for (const row of rows) {
			row.addEventListener("mouseenter", () => show(row));
			row.addEventListener("mouseleave", hide);
			row.addEventListener("focus", () => show(row));
			row.addEventListener("blur", hide);
		}
		window.addEventListener("scroll", hide, { passive: true });
	}
})();
