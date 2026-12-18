// Evaluated only inside Deck's workstation tab. The phone receives inert layout
// data, never scripts, URLs, cookies or an HTTP connection to the workstation.
module.exports = async function surface({action, fresh}) {
    if (typeof ui === 'undefined' || !document.getElementById('app')) throw Error('Deck unavailable');
    if (fresh || !window.deckDisplay) {
        const display = window.deckDisplay = {
            ids: new WeakMap(), nodes: new Map(), serial: 0, dirty: true
        };
        new MutationObserver(() => display.dirty = true).observe(document.documentElement, {
            subtree:true, attributes:true, characterData:true, childList:true
        });
    }
    const d = window.deckDisplay;
    const scope = () => JSON.stringify([ui.view, ui.task, ui.pane]);
    if (action && action.session === d.session && d.scope === scope()) {
        const el = d.nodes.get(action.id);
        const sheet = document.querySelector('#sheet:not([hidden])');
        if (action.kind === 'back') {
            if (!sheet && (ui.view === 'task' || ui.view === 'deck')) goBack();
        } else if (el?.isConnected && (!sheet || sheet.contains(el)) &&
                   !el.closest('[hidden]') && el.getClientRects().length) {
            if (action.kind === 'edit' && el.matches('textarea,input[type=search],input[type=text],input:not([type])') &&
                !el.disabled && !el.readOnly && typeof action.value === 'string') {
                el.value = action.value;
                el.dispatchEvent(new Event('input', {bubbles:true}));
            } else if (action.kind === 'select' && el.matches('select') && !el.disabled &&
                       Number.isInteger(action.index) && el.options[action.index] && !el.options[action.index].disabled) {
                el.selectedIndex = action.index;
                el.dispatchEvent(new Event('change', {bubbles:true}));
            } else if (action.kind === 'swipe' && el.matches('#tasks .row')) {
                const touch = (type, x) => el.dispatchEvent(new TouchEvent(type, {
                    bubbles:true, cancelable:true, touches:type === 'touchend' ? [] :
                        [new Touch({identifier:1, target:el, clientX:x, clientY:30})]
                }));
                touch('touchstart', 100);
                touch('touchmove', 100 + Math.max(-95, Math.min(95, action.dx)));
                touch('touchend');
            } else if (action.kind === 'history' && el.id === 'mlist') {
                el.scrollTop = 0;
                if (typeof pageBack === 'function') void pageBack();
            } else if (action.kind === 'latest' && el.id === 'mlist') {
                el.scrollTop = el.scrollHeight;
            } else if (action.kind === 'menu' && el.closest('#tasks .row')) {
                el.dispatchEvent(new MouseEvent('contextmenu', {bubbles:true, cancelable:true}));
            } else if (action.kind === 'tap' && !el.closest('a,input[type=file]')) {
                const row = el.closest('#tasks .block .row');
                if (row) {
                    if (ui.hold) closeSwiped();
                    else openTask(row.parentElement.dataset.id);
                } else if (el.closest('#deckscreen')) {
                    const box = el.getBoundingClientRect();
                    el.dispatchEvent(new MouseEvent('click', {bubbles:true,
                        clientX: box.left + box.width * action.x, clientY: box.top + box.height * action.y}));
                } else if (el instanceof HTMLElement) el.click();
                else el.closest('button')?.click();
            }
        }
        d.dirty = true;
    }
    if ((action || fresh) && ui.busy?.done)
        await Promise.race([ui.busy.done, new Promise(resolve => setTimeout(resolve, 350))]);
    if (!d.dirty) return null;
    d.dirty = false;
    if (d.scope !== scope()) {
        d.scope = scope();
        d.session = crypto.randomUUID();
    }
    const nodes = new Map();
    function describe(el) {
        if (el.nodeType === Node.TEXT_NODE) return el.data;
        if (el.nodeType !== Node.ELEMENT_NODE || el.hidden ||
            el.matches('script,style,link,iframe,object,embed,template,input[type=password],input[type=file]')) return null;
        let id = d.ids.get(el);
        if (!id) d.ids.set(el, id = ++d.serial);
        nodes.set(id, el);
        const attrs = {};
        for (const {name, value} of el.attributes) {
            if (/^(id|class|style|role|type|open|maxlength|disabled|readonly|placeholder|rows|aria-[\w-]+|viewBox|d|cx|cy|r|x|y|width|height|fill|stroke|stroke-width|points|data-(kind|k))$/.test(name))
                attrs[name] = value;
        }
        if (el.matches('option') && el.selected) attrs.selected = '';
        if (el.matches('input,textarea')) attrs.value = el.value;
        return [el.localName, id, attrs, Array.from(el.childNodes, describe).filter(v => v !== null)];
    }
    const state = {
        session:d.session, view:ui.view, pane:ui.pane, theme:document.documentElement.style.cssText,
        classes:document.body.className, tree:Array.from(document.body.children, describe).filter(Boolean)
    };
    d.nodes = nodes;
    if (fresh) state.css = Array.from(document.styleSheets, sheet =>
        Array.from(sheet.cssRules, rule => rule.cssText).join('\n')).join('\n');
    return state;
};
