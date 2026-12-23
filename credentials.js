// Shows whatever Tango returned for a card. Brands differ: some give a number and PIN, others a link.
window.CardbedCredentials = {
  // Returns the main value, for a copy button.
  render(box, reward, orderId) {
    const list = Array.isArray(reward?.credentialList) && reward.credentialList.length
      ? reward.credentialList.map((c) => [c.label, c.value])
      : Object.entries(reward?.credentials || {});
    box.replaceChildren();
    const add = (label, node) => {
      const row = document.createElement('div');
      row.className = 'p-2.5 rounded-xl bg-slate-900 border border-slate-800';
      const name = document.createElement('span');
      name.className = 'block text-xs text-slate-400';
      name.textContent = label;
      node.className += ' font-mono text-sm font-bold break-all';
      row.append(name, node);
      box.append(row);
    };
    for (const [label, value] of list) {
      const text = String(value);
      const isLink = /^https:\/\//i.test(text);
      const node = document.createElement(isLink ? 'a' : 'span');
      node.textContent = text;
      node.className = isLink ? 'text-amber-300 underline' : 'text-white';
      if (isLink) Object.assign(node, { href: text, target: '_blank', rel: 'noopener noreferrer' });
      add(label, node);
    }
    const ref = document.createElement('span');
    ref.className = 'text-slate-300';
    ref.textContent = orderId || '';
    add('Order reference', ref);
    return list.length ? String(list[0][1]) : orderId || '';
  },
};
