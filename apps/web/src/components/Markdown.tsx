"use client";

/**
 * Renders AI answer prose (not command blocks, which Chat renders separately
 * with Review & Copy) as markdown: headings, bold, lists, tables, rules, links.
 *
 * Safety: raw HTML is skipped and images are dropped (an image URL would make
 * the browser fetch from wherever the model points it). Links open in a new
 * tab without a referrer.
 */

import ReactMarkdown, { type Components } from "react-markdown";
import remarkGfm from "remark-gfm";

// Inline KB citations the model copies from the context block:
//   [KB#1 | doc=<uuid>#page_1 | file=x.pdf]   [KB#1 | doc=<uuid>#page_1]   [KB:<uuid>#page_1]
const KB_CITATION = /\[KB(?:#(\d+)\s*\|\s*doc=([^\]|#\s]+)(?:#([^\]|\s]+))?(?:\s*\|[^\]]*)?|:([^\]#\s]+)(?:#([^\]\s]+))?)\]/g;

/** Turn inline citations into links the `a` renderer shows as chips. */
function linkCitations(text: string): string {
  return text.replace(KB_CITATION, (_m, n, doc1, ptr1, doc2, ptr2) => {
    const doc = (doc1 ?? doc2 ?? "") as string;
    const ptr = (ptr1 ?? ptr2 ?? "") as string;
    const label = [n ? `KB#${n}` : "KB", ptr.replace(/_/g, " ")].filter(Boolean).join(" · ");
    return `[${label}](#kb-cite "${doc}${ptr ? `#${ptr}` : ""}")`;
  });
}

const components: Components = {
  h1: ({ children }) => <h3 className="mb-1 mt-3 text-base font-semibold text-ink-100">{children}</h3>,
  h2: ({ children }) => <h3 className="mb-1 mt-3 text-base font-semibold text-ink-100">{children}</h3>,
  h3: ({ children }) => <h4 className="mb-1 mt-3 text-sm font-semibold text-ink-100">{children}</h4>,
  h4: ({ children }) => <h5 className="mb-1 mt-2 text-sm font-semibold text-ink-200">{children}</h5>,
  h5: ({ children }) => <h5 className="mb-1 mt-2 text-sm font-semibold text-ink-200">{children}</h5>,
  h6: ({ children }) => <h5 className="mb-1 mt-2 text-sm font-semibold text-ink-200">{children}</h5>,
  p: ({ children }) => <p className="my-1.5 leading-relaxed">{children}</p>,
  strong: ({ children }) => <strong className="font-semibold text-ink-50">{children}</strong>,
  em: ({ children }) => <em className="italic">{children}</em>,
  ul: ({ children }) => <ul className="my-1.5 list-disc space-y-0.5 pl-5">{children}</ul>,
  ol: ({ children }) => <ol className="my-1.5 list-decimal space-y-0.5 pl-5">{children}</ol>,
  li: ({ children }) => <li className="leading-relaxed">{children}</li>,
  hr: () => <hr className="my-3 border-white/10" />,
  blockquote: ({ children }) => (
    <blockquote className="my-2 border-l-2 border-white/20 pl-3 text-ink-300">{children}</blockquote>
  ),
  // Inline code. (Fenced blocks never get here: Chat splits them out first.)
  code: ({ children }) => (
    <code className="rounded bg-black/50 px-1 py-0.5 font-mono text-[0.85em] text-ink-100">{children}</code>
  ),
  pre: ({ children }) => (
    <pre className="my-2 overflow-x-auto rounded-md bg-black/60 p-2 font-mono text-xs">{children}</pre>
  ),
  table: ({ children }) => (
    <div className="my-2 overflow-x-auto">
      <table className="min-w-full border-collapse text-xs">{children}</table>
    </div>
  ),
  th: ({ children }) => <th className="border border-white/10 bg-white/5 px-2 py-1 text-left font-semibold">{children}</th>,
  td: ({ children }) => <td className="border border-white/10 px-2 py-1 align-top">{children}</td>,
  a: ({ href, title, children }) => {
    if (href === "#kb-cite") {
      return (
        <span
          title={title ?? undefined}
          className="mx-0.5 inline-flex items-center gap-1 rounded-full border border-brand-green/30 bg-brand-green/5 px-2 py-0.5 align-baseline text-[10px] font-normal text-brand-green"
        >
          <span className="opacity-60">§</span>
          {children}
        </span>
      );
    }
    return (
      <a href={href} title={title ?? undefined} target="_blank" rel="noopener noreferrer" className="text-cyan-400 underline hover:text-cyan-300">
        {children}
      </a>
    );
  },
};

export default function Markdown({ text }: { text: string }) {
  return (
    <div className="text-sm text-ink-100 [overflow-wrap:anywhere]">
      <ReactMarkdown
        remarkPlugins={[remarkGfm]}
        components={components}
        skipHtml
        disallowedElements={["img"]}
        unwrapDisallowed
      >
        {linkCitations(text)}
      </ReactMarkdown>
    </div>
  );
}
