import type { Tone } from "./model";

/**
 * Keys are drawn as SVG rather than set with `setTitle`, because a slot key shows
 * several things at once (what it is, where it lands, whether it's live) and a title
 * can't separate them.
 */
export type KeyFace = {
	/** Large center text: usually the source name. */
	primary: string;
	/** Small top line: the view, group or role. */
	secondary?: string;
	/** Small bottom-right text: page "2/11", look "Int LUT". */
	badge?: string;
	/** Colour from the destination state (control-protocol-v2.md §5). */
	tone: Tone;
	/** Thick white border, e.g. the deck's active view. */
	highlight?: boolean;
	/** Dimmed with a slash: Nexus not running, or nothing in this slot. */
	unavailable?: boolean;
	/** Draw nothing but the dark key, for an empty source slot. */
	blank?: boolean;
};

const SIZE = 144;

export const TONES: Record<Tone, { fill: string; border: string; text: string; sub: string }> = {
	idle: { fill: "#1c1c1e", border: "#475569", text: "#f2f2f7", sub: "#9a9aa0" },
	ok: { fill: "#16a34a", border: "#16a34a", text: "#ffffff", sub: "#ffffffcc" },
	pending: { fill: "#1c1c1e", border: "#22c55e", text: "#f2f2f7", sub: "#86efac" },
	warn: { fill: "#d97706", border: "#d97706", text: "#ffffff", sub: "#ffffffcc" },
	error: { fill: "#dc2626", border: "#dc2626", text: "#ffffff", sub: "#ffffffcc" },
	protected: { fill: "#52525b", border: "#71717a", text: "#e4e4e7", sub: "#d4d4d8" }
};

function escapeXML(value: string): string {
	return value.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
}

/** Splits a label across at most `maxLines`, breaking on spaces where possible. */
export function wrap(text: string, maxChars: number, maxLines: number): string[] {
	const words = text.trim().split(/\s+/).filter(Boolean);
	const lines: string[] = [];
	let current = "";
	for (const word of words) {
		const candidate = current.length === 0 ? word : `${current} ${word}`;
		if (candidate.length <= maxChars) {
			current = candidate;
			continue;
		}
		if (current.length > 0) {
			lines.push(current);
			current = word;
		} else {
			lines.push(word.slice(0, maxChars));
			current = word.slice(maxChars);
		}
		if (lines.length === maxLines) {
			break;
		}
	}
	if (lines.length < maxLines && current.length > 0) {
		lines.push(current);
	}
	if (lines.length === maxLines && lines.join(" ").length < text.trim().length) {
		const last = lines[maxLines - 1]!;
		lines[maxLines - 1] = `${last.slice(0, Math.max(0, maxChars - 1))}…`;
	}
	return lines;
}

const FONT = `font-family="system-ui, -apple-system, Helvetica, sans-serif"`;

export function renderSVG(face: KeyFace): string {
	const tone = TONES[face.tone];
	if (face.blank) {
		return `<svg xmlns="http://www.w3.org/2000/svg" width="${SIZE}" height="${SIZE}" viewBox="0 0 ${SIZE} ${SIZE}"><rect width="${SIZE}" height="${SIZE}" rx="18" fill="#000000"/></svg>`;
	}
	const borderWidth = face.highlight ? 8 : face.tone === "pending" ? 6 : 3;
	const border = face.highlight ? "#ffffff" : tone.border;
	const opacity = face.unavailable ? 0.35 : 1;

	const hasSecondary = Boolean(face.secondary);
	const primaryLines = wrap(face.primary, 11, hasSecondary ? 2 : 3);
	const lineHeight = 22;
	const centerY = hasSecondary ? 84 : 76;
	const startY = centerY - ((primaryLines.length - 1) * lineHeight) / 2;

	const primary = primaryLines
		.map(
			(line, index) =>
				`<text x="${SIZE / 2}" y="${startY + index * lineHeight}" ${FONT} font-size="20" font-weight="600" fill="${tone.text}" text-anchor="middle" dominant-baseline="middle">${escapeXML(line)}</text>`
		)
		.join("");
	const secondary = hasSecondary
		? `<text x="${SIZE / 2}" y="28" ${FONT} font-size="14" font-weight="500" fill="${tone.sub}" text-anchor="middle" dominant-baseline="middle">${escapeXML(wrap(face.secondary!, 15, 1)[0] ?? "")}</text>`
		: "";
	const badge = face.badge
		? `<text x="${SIZE - 12}" y="${SIZE - 12}" ${FONT} font-size="13" font-weight="600" fill="${tone.sub}" text-anchor="end">${escapeXML(face.badge)}</text>`
		: "";
	const slash = face.unavailable
		? `<line x1="24" y1="24" x2="${SIZE - 24}" y2="${SIZE - 24}" stroke="#8e8e93" stroke-width="5" stroke-linecap="round"/>`
		: "";

	return `<svg xmlns="http://www.w3.org/2000/svg" width="${SIZE}" height="${SIZE}" viewBox="0 0 ${SIZE} ${SIZE}">
<rect x="0" y="0" width="${SIZE}" height="${SIZE}" rx="18" fill="#000000"/>
<g opacity="${opacity}">
<rect x="${borderWidth / 2}" y="${borderWidth / 2}" width="${SIZE - borderWidth}" height="${SIZE - borderWidth}" rx="16" fill="${tone.fill}" stroke="${border}" stroke-width="${borderWidth}"/>
${secondary}${primary}${badge}${slash}
</g>
</svg>`;
}

export function renderKey(face: KeyFace): string {
	return `data:image/svg+xml;charset=utf8,${encodeURIComponent(renderSVG(face))}`;
}
