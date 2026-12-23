// Replaces the simulated actions in index.html with real ones when config.js has Supabase keys.
(() => {
  const { supabaseUrl, supabaseKey } = window.CARDBED_CONFIG || {};
  if (!supabaseUrl || !supabaseKey) return;

  state.live = true;
  state.cards = [];
  state.ledger = [];
  state.yieldEarned = 0;
  state.liveMicroOffset = 0;

  const $ = (id) => document.getElementById(id);
  const money = (n) => `$${Number(n).toFixed(2)}`;
  let db;
  let brands = [];
  let transfers = [];
  let busy = false;

  function el(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text !== undefined) node.textContent = text;
    return node;
  }

  // Runs one action at a time and shows any failure.
  async function run(action) {
    if (busy) return;
    busy = true;
    try {
      await action();
    } catch (err) {
      showToast(err.message || 'Something went wrong. Please try again.', 'rose');
    } finally {
      busy = false;
    }
  }

  // The server answered with an error, as opposed to the connection failing.
  class ServerError extends Error {}

  async function call(name, body) {
    const { data, error } = await db.functions.invoke(name, { body });
    if (!error) return data;
    if (error.context instanceof Response) {
      const reply = await error.context.json().catch(() => ({}));
      const message = reply.error || 'Something went wrong. Please try again.';
      throw error.context.status >= 500 ? new Error(message) : new ServerError(message);
    }
    throw new Error('Connection problem. Try again: you will not be charged twice.');
  }

  // Reuses the same key until the server gives a definite answer, so a retry never pays twice.
  async function callOnce(name, body) {
    const slot = `cardbed:${name}:${JSON.stringify(body)}`;
    const idempotencyKey = sessionStorage.getItem(slot) || crypto.randomUUID();
    sessionStorage.setItem(slot, idempotencyKey);
    try {
      const data = await call(name, { ...body, idempotencyKey });
      sessionStorage.removeItem(slot);
      return data;
    } catch (err) {
      if (err instanceof ServerError) sessionStorage.removeItem(slot);
      throw err;
    }
  }

  async function dbCall(name, args) {
    const { data, error } = await db.rpc(name, args);
    if (error) throw new Error(error.message);
    return data;
  }

  // ---------- Loading ----------

  async function refresh() {
    const vault = await dbCall('get_vault');
    if (!vault) throw new Error('Your wallet could not be loaded.');
    const daysAgo = (d) => Math.floor((Date.now() - new Date(d)) / 86400000);

    state.cards = vault.cards.map((c) => ({
      id: c.utid, utid: c.utid, brand: c.brand, tag: c.tag, accent: c.accent,
      balance: Number(c.balance), addedDaysAgo: daysAgo(c.created_at),
    }));
    // Whatever is not assigned to a brand is spendable yield.
    const unassigned = Number(vault.balance) - state.cards.reduce((sum, c) => sum + c.balance, 0);
    state.yieldEarned = unassigned;
    state.liveMicroOffset = 0;
    state.ledger = vault.ledger.map((e) => ({
      id: e.id, type: e.type, title: e.description, subtitle: e.type.replaceAll('_', ' '),
      amount: Number(e.amount), timestamp: new Date(e.created_at).toLocaleString(),
    }));
    transfers = vault.transfers;
    renderVaultCards();
    renderLedger();
    renderTransfers();
    updateBalanceDisplay();
  }

  function renderTransfers() {
    let box = $('live-transfers');
    if (!box) {
      box = el('section', 'rounded-3xl bg-slate-900/70 border border-slate-800 p-5 sm:p-6 space-y-3');
      box.id = 'live-transfers';
      $('vault-cards-grid').parentElement.after(box);
    }
    box.classList.toggle('hidden', transfers.length === 0);
    box.replaceChildren(el('h3', 'text-base sm:text-lg font-bold text-white', 'Issued Cards & Gifts'));
    const labels = {
      pending_claim: 'Waiting to be opened', processing: 'Being issued',
      failed: 'Not issued, refunded', cancelled: 'Cancelled, refunded',
    };
    for (const t of transfers) {
      const row = el('div', 'flex flex-wrap items-center justify-between gap-2 p-3 rounded-2xl bg-slate-950/80 border border-slate-800');
      const info = el('div', 'min-w-0');
      const to = t.kind === 'gift' ? ` to ${t.recipient_contact}` : '';
      info.append(
        el('p', 'text-sm font-semibold text-white break-words', `${money(t.amount_usd)} ${t.brand}${to}`),
        el('p', 'text-xs text-slate-400', labels[t.status] || (t.kind === 'gift' ? 'Opened' : 'Ready to use')),
      );
      const actions = el('div', 'flex gap-2');
      const button = (label, onClick) => {
        const b = el('button', 'px-3 py-1.5 rounded-lg bg-slate-800 hover:bg-slate-700 border border-slate-700 text-xs font-semibold text-white', label);
        b.onclick = onClick;
        actions.append(b);
      };
      if (t.credentials && t.status === 'minted_tango') {
        button('Show card', () => showCard(t.brand, t.amount_usd, t.credentials, t.tango_reference_order_id));
      }
      if (t.claim_token) {
        button('Copy link', () => copyText(giftLink(t.claim_token), 'Gift link copied'));
        button('Cancel', () => run(async () => {
          if (!confirm(`Cancel this gift and return ${money(t.amount_usd)} to your balance?`)) return;
          const cancelled = await dbCall('cancel_gift', { p_transfer_id: t.id });
          showToast(cancelled ? 'Gift cancelled and refunded' : 'This gift was already opened', cancelled ? 'emerald' : 'rose');
          await refresh();
        }));
      }
      row.append(info, actions);
      box.append(row);
    }
  }

  const giftLink = (token) => new URL(`claim.html#${token}`, location.href).href;

  async function copyText(text, message) {
    try {
      await navigator.clipboard.writeText(text);
      showToast(message, 'emerald');
    } catch {
      prompt('Copy this:', text);
    }
  }

  function showCard(brand, amount, reward, orderId) {
    $('minted-brand-title').textContent = brand;
    $('minted-amount').textContent = Number(amount).toFixed(2);
    $('minted-demo-barcode').classList.add('hidden');
    $('minted-demo-details').classList.add('hidden');
    const box = $('minted-live');
    box.classList.remove('hidden');
    state.lastMintedCode = CardbedCredentials.render(box, reward, orderId);
    const modal = $('tango-mint-modal');
    modal.classList.remove('hidden');
    modal.classList.add('flex');
  }

  // ---------- Actions that replace the simulated ones ----------

  window.depositFunds = (amount, brandName) => run(async () => {
    const brand = brands.find((b) => b.name === brandName)
      || brands.find((b) => b.utid === state.cards[0]?.utid) || brands[0];
    const { url } = await call('create-deposit', { utid: brand.utid, amountUsd: Number(amount) });
    location.href = url;
  });

  window.wakeAndSpendCard = (utid) => run(async () => {
    const card = state.cards.find((c) => c.id === utid);
    if (!card) return;
    if (card.balance < 5) throw new Error('A card needs at least $5.00.');
    const entered = prompt(
      `How much ${card.brand} credit do you want to turn into a gift card? This can't be undone. (Available: ${money(card.balance)})`,
      Math.min(25, card.balance).toFixed(2),
    );
    if (entered === null) return;
    const amountUsd = Number(entered.replace(/[$,\s]/g, ''));
    if (!(amountUsd >= 5 && amountUsd <= card.balance)) {
      throw new Error(`Enter an amount from $5.00 to ${money(card.balance)}.`);
    }
    try {
      const result = await callOnce('issue-card', { utid, amountUsd });
      if (result.status === 'minted_tango') showCard(card.brand, amountUsd, result.credentials, result.orderId);
      else showToast('Your card is being issued. It will appear under Issued Cards shortly.', 'amber');
    } finally {
      await refresh();
    }
  });

  window.copyMintedCode = () => copyText(state.lastMintedCode, 'Copied to clipboard');

  window.sendFractionalGift = () => run(async () => {
    const recipient = $('gift-recipient-input').value.trim();
    const result = await callOnce('send-gift', {
      utid: $('gift-source-select').value,
      amountUsd: Number($('gift-amount-input').value),
      channel: $('gift-channel-select').value,
      recipient,
      theme: state.wrapTheme,
      message: $('gift-note-input').value,
    });
    closeGiftWrapModal();
    if (result.delivered) showToast(`Gift sent to ${recipient}`, 'emerald');
    else await copyText(result.link, 'Gift ready. The link is copied, so you can send it yourself.');
    await refresh();
  });

  // The +30 days button is a simulation, so live mode uses its slot to make yield spendable.
  window.simulateThirtyDays = () => run(async () => {
    const target = state.cards[0] || brands[0] && { utid: brands[0].utid, brand: brands[0].name };
    const added = Number(await dbCall('allocate_yield', { p_utid: target.utid }));
    showToast(added > 0 ? `Moved ${money(added)} of yield to ${target.brand}` : 'Less than one cent of yield to move so far', 'emerald');
    await refresh();
  });

  // ---------- Page setup ----------

  function setUpPage() {
    $('simulate-btn').title = 'Add earned yield to your largest brand balance';
    $('simulate-btn').querySelector('span').textContent = 'Use Earned Yield';
    $('gift-recipient-input').value = '';
    $('gift-channel-select').replaceChildren(
      new Option('Email', 'email'), new Option('SMS text', 'sms'), new Option('Link to share (Venmo, Cash App, chat)', 'link'),
    );
    $('gift-recipient-input').placeholder = 'Email, +1 phone, or a name';
    // Issuing and authorizing physical cards needs a card program that is not connected yet.
    $('physical-card-section').firstElementChild.classList.add('hidden');
    $('nav-card-status-btn').classList.add('hidden');
    $('nav-card-status-btn').classList.remove('inline-flex');
    updateGiftPreview();
  }

  function showSignIn() {
    if ($('sign-in')) return;
    const overlay = el('div', 'fixed inset-0 z-50 flex items-center justify-center bg-slate-950 p-4');
    overlay.id = 'sign-in';
    const form = el('form', 'bg-slate-900 border border-slate-700 rounded-3xl max-w-sm w-full p-6 space-y-4');
    const label = el('label', 'block text-sm text-slate-300', "Enter your email and we'll send you a sign-in link.");
    label.htmlFor = 'sign-in-email';
    const input = el('input', 'w-full px-3.5 py-2.5 rounded-xl bg-slate-950 border border-slate-700 text-white');
    Object.assign(input, { id: 'sign-in-email', type: 'email', required: true, autocomplete: 'email' });
    const button = el('button', 'w-full py-3 rounded-2xl bg-amber-400 hover:bg-amber-300 text-slate-950 font-bold text-sm', 'Email me a link');
    form.append(el('h2', 'text-xl font-bold text-white', 'Sign in to Cardbed'), label, input, button);
    form.onsubmit = (event) => {
      event.preventDefault();
      run(async () => {
        const { error } = await db.auth.signInWithOtp({
          email: input.value.trim(),
          options: { emailRedirectTo: location.origin + location.pathname },
        });
        if (error) throw new Error(error.message);
        label.textContent = `Check ${input.value.trim()} for your sign-in link.`;
        input.remove();
        button.remove();
      });
    };
    overlay.append(form);
    document.body.append(overlay);
  }

  function addSignOut() {
    if ($('sign-out')) return;
    const b = el('button', 'px-3 py-2 rounded-xl text-xs sm:text-sm font-medium bg-slate-900 border border-slate-700 text-slate-200', 'Sign out');
    b.id = 'sign-out';
    b.onclick = async () => {
      await db.auth.signOut();
      location.reload();
    };
    $('nav-card-status-btn').after(b);
  }

  async function start() {
    setUpPage();
    const { createClient } = await import('https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2.49.1/+esm');
    db = createClient(supabaseUrl, supabaseKey);

    const { data: { session } } = await db.auth.getSession();
    if (!session) {
      showSignIn();
      db.auth.onAuthStateChange((event) => event === 'SIGNED_IN' && location.reload());
      return;
    }
    addSignOut();
    const { data, error } = await db.from('brands').select('utid,name').order('name');
    if (error) throw new Error(error.message);
    brands = data;
    $('deposit-brand-select').replaceChildren(...brands.map((b) => new Option(b.name, b.name)));
    await refresh();

    const deposit = new URLSearchParams(location.search).get('deposit');
    if (deposit) {
      history.replaceState(null, '', location.pathname);
      if (deposit === 'success') {
        showToast('Payment received. Your balance updates as soon as it is confirmed.', 'emerald');
        for (const wait of [3000, 10000]) setTimeout(() => refresh().catch(console.error), wait);
      } else {
        showToast('Deposit cancelled. You were not charged.', 'amber');
      }
    }
  }

  window.addEventListener('DOMContentLoaded', () => start().catch((err) => {
    console.error(err);
    showToast('Cardbed could not load. Please refresh the page.', 'rose');
  }));
})();
