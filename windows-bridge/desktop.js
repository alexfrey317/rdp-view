// Runs in an isolated world in the selected main frame. Send a presentation
// tree, never page markup, JS, storage, form values or link destinations.
(expected, action) => {
    if (location.href !== expected || !document.body) return null;
    const state = globalThis[Symbol.for('relay.document')] ??= { ids:new WeakMap(), next:1, targets:new Map(), images:new WeakMap() };
    const visible = e => {
        const css = getComputedStyle(e);
        return !e.hidden && css.display !== 'none' && css.visibility === 'visible' && css.opacity !== '0';
    };
    const editable = e => (e.matches('textarea,input') &&
        ['textarea','text','search','url','email','tel','number'].includes(e.type) &&
        !e.readOnly && !e.disabled && !e.form?.querySelector('input[type=password]') &&
        !/pass|token|secret|one.time|otp|credit|card|cc-|verification|pin\b/i.test(
            [e.autocomplete,e.name,e.id,e.placeholder,e.getAttribute('aria-label')].join(' ')));
    const buttonText = e => e.matches('input[type=submit],input[type=button],input[type=reset]') ? e.value : '';
    // Stable DOM identity is distinct from the revocable action IDs sent to
    // the phone. Two forms can have the same action URL and different data.
    function key(e) {
        if (!e) return null;
        state.keys ??= new WeakMap();
        if (!state.keys.has(e)) state.keys.set(e,state.next++);
        return state.keys.get(e);
    }
    const identity = e => JSON.stringify([
        e.type, e.name, e.href, e.getAttribute('aria-label'), e.title, e.formAction, e.form?.action, key(e.form),
        e.formMethod, e.form?.method,
        e instanceof HTMLButtonElement ? e.value : buttonText(e), e.innerText,
        Array.from(e.querySelectorAll('img'), img=>[img.alt,img.currentSrc])
    ]);
    const clickable = e => !e.matches(':disabled,[aria-disabled=true]') &&
        e.checkVisibility({opacityProperty:true,visibilityProperty:true}) && visible(e);
    const recovery = e => e.matches('input[type=radio],input[type=checkbox]') || e.type === 'reset';
    // A page may hide a field between capture and submission, even inside a
    // hidden ancestor. Never let a form submit a Relay draft in that state.
    function missingDraft(form, targets) {
        if (!form || !state.written) return false;
        return Array.from(form.elements).some(field=>{
            const draft = state.written.get(field);
            if (!draft?.value || field.matches(':disabled')) return false;
            if (editable(field) && !field.value) return false; // Reset while hidden.
            const mapped = targets.get(state.ids.get(field));
            return mapped?.editor !== draft.editor || !editable(field) || field.value !== draft.value ||
                !field.checkVisibility({opacityProperty:true,visibilityProperty:true}) || !visible(field);
        });
    }
    // Scan once per root during capture. form.elements omits image submitters.
    // A new invocation after input/change handlers must see the live default.
    const defaults = new Map();
    function defaultButton(e) {
        if (!e.form || e.type === 'textarea') return null;
        const root = e.getRootNode();
        if (!defaults.has(root)) {
            const first = new Map();
            for (const el of root.querySelectorAll('button,input')) {
                if (el.form && !first.has(el.form) && (el.type === 'submit' || el.type === 'image'))
                    first.set(el.form,el);
            }
            defaults.set(root,first);
        }
        return defaults.get(root).get(e.form);
    }
    const enterKey = submit => submit ? JSON.stringify([key(submit),identity(submit)]) : null;
    function enter(entry) {
        const {e} = entry;
        if (!e.form || e.type === 'textarea' || !e.isConnected || entry.identity !== identity(e) ||
            missingDraft(e.form,state.targets)) return;
        const submit = defaultButton(e);
        if (entry.enterKey !== enterKey(submit)) return;
        if (submit) {
            // Honor the page's default submitter, including disabled state,
            // click handlers, formaction and its name/value pair.
            const shown = state.targets.get(state.ids.get(submit));
            if (shown?.kind === 'click' && shown.identity === identity(submit) && clickable(submit))
                submit.click();
        } else if (Array.from(e.form.elements).filter(el=>
            ['text','search','tel','url','email','password','number'].includes(el.type)).length === 1) {
            e.form.requestSubmit();
        }
    }
    function perform(entry, blocked) {
        const {e, kind} = entry;
        if (!e.isConnected || e.matches(':disabled') || !e.checkVisibility() || !visible(e) ||
            entry.identity !== identity(e)) return false;
        if (kind === 'edit' && editable(e) && entry.value === e.value && typeof action.text === 'string' && !e.isContentEditable) {
            e.value = action.text;
            entry.value = e.value;
            (state.written ??= new WeakMap()).set(e, {value:e.value,editor:entry.editor});
            e.dispatchEvent(new Event('input',{bubbles:true}));
            if (action.commit) e.dispatchEvent(new Event('change',{bubbles:true}));
            if (action.enter && !blocked) enter(entry);
        } else if (kind === 'select' && e instanceof HTMLSelectElement &&
                   e.options[action.option]?.text === action.text && !e.options[action.option].disabled) {
            e.selectedIndex = action.option;
            for (const name of ['input','change']) e.dispatchEvent(new Event(name,{bubbles:true}));
        } else if (kind === 'click' && Object.keys(action).every(k=>k==='node'||k==='blocked') &&
                   clickable(e) && (recovery(e) || !blocked)) {
            e.click();
        } else return false;
        return true;
    }
    if (action) {
        // Typing addresses the stable editor. Enter and taps always require
        // the exact action that was displayed when the user sent them.
        const editing = typeof action.text === 'string' && !action.enter && action.option === undefined;
        const entry = state.targets.get(action.node) ?? (editing && state.editors.get(action.node));
        if (!entry) return false;
        const form = entry.e.form;
        if (!form) return perform(entry,false);
        const blocked = action.blocked || missingDraft(form,state.targets);
        // A recovery control can also submit via a synchronous change handler.
        // Limit interception to this form and the duration of the Relay action.
        function guard(event) {
            if (event.target === form && (blocked || missingDraft(form,state.targets))) {
                event.preventDefault();
                event.stopImmediatePropagation();
            }
        }
        const root = form.getRootNode();
        root.addEventListener('submit',guard,true);
        try { return perform(entry,blocked); }
        finally { root.removeEventListener('submit',guard,true); }
    }
    const tags = new Set(('main article section aside header footer nav div span h1 h2 h3 h4 h5 h6 p pre code blockquote ' +
        'ul ol li dl dt dd b strong i em s del ins small sup sub br hr table thead tbody tr th td time summary').split(' '));
    const targets = new Map();
    const editors = new Map();
    const forms = new Set();
    let budget = 420000, count = 0, truncated = false;
    function text(s) {
        if (s.length > budget) truncated = true;
        s = s.slice(0, Math.max(0,budget));
        budget -= s.length;
        return s;
    }
    function walk(e, depth) {
        if (++count > 12000 || depth > 80 || budget <= 0) { truncated = true; return null; }
        if (e.nodeType === 3) return text(e.data);
        if (!(e instanceof HTMLElement) || e.matches('script,style,noscript,template,iframe,object,embed,link,meta,input[type=hidden]') || !visible(e)) return null;
        let tag = e.localName;
        const label = () => e.getAttribute('aria-label') || e.title || '';
        let id = state.ids.get(e) ?? state.next++;
        const prior = state.targets.get(id);
        // A single-page app can reuse the same element for a new action.
        if (prior && prior.identity !== identity(e))
            id = state.next++;
        if (state.written?.has(e) && editable(e) && state.written.get(e).value !== e.value) {
            state.written.delete(e);
            id = state.next++;
        }
        state.ids.set(e,id);
        const node = {id, tag:tags.has(tag) ? tag : 'div'};
        if (e.form instanceof HTMLFormElement) {
            forms.add(e.form);
            if (!state.ids.has(e.form)) state.ids.set(e.form,state.next++);
            node.form = state.ids.get(e.form);
        }
        function bind(kind) {
            const entry = {e,kind,identity:identity(e)};
            if (kind === 'edit') {
                entry.value = e.value;
                entry.enterKey = enterKey(defaultButton(e));
                // Changing the default invalidates queued Enter messages.
                // Keep the local editor and its selection if only that changed.
                const editor = state.targets.get(id);
                node.editor = entry.editor = editor?.editor ?? id;
                editors.set(entry.editor,entry);
                if (editor && editor.enterKey !== entry.enterKey) {
                    node.id = id = state.next++;
                    state.ids.set(e,id);
                }
            }
            targets.set(id,entry);
        }
        if (e.isContentEditable || e.matches('canvas,video,audio')) return '[Open on PC]';
        if (tag === 'img') {
            // Only thumbnails of already decoded, canvas-readable images.
            // Never forward resource URLs or fetch anything from the phone.
            if (e.complete && e.naturalWidth && budget > 60000 && e.width > 12) {
                let cached = state.images.get(e);
                if (cached?.source !== e.currentSrc) {
                    cached = {source:e.currentSrc};
                    state.images.set(e,cached);
                    try {
                        const canvas = document.createElement('canvas');
                        const scale = Math.min(1, 480/Math.max(e.naturalWidth,e.naturalHeight));
                        canvas.width = Math.max(1,e.naturalWidth*scale);
                        canvas.height = Math.max(1,e.naturalHeight*scale);
                        canvas.getContext('2d').drawImage(e,0,0,canvas.width,canvas.height);
                        cached.data = canvas.toDataURL('image/jpeg',0.7);
                    } catch { /* Cross-origin images fall back to alt text. */ }
                }
                if (cached.data && cached.data.length < 50000) {
                    node.tag='img';
                    node.src=text(cached.data);
                    return node;
                }
            }
            node.tag = 'span';
            node.children = [text(e.alt || '')];
            return node;
        }
        if (e.matches('textarea,input:not([type=submit],[type=button],[type=reset],[type=radio],[type=checkbox])')) {
            if (!editable(e) || (e.value && state.written?.get(e)?.value !== e.value)) {
                node.children = ['[Edit on PC]'];
                node.unavailable = !e.matches(':disabled');
                return node;
            }
            node.tag = tag;
            node.draft = !!e.value;
            node.hint = text(e.placeholder || label());
            if (!e.disabled) bind('edit');
            return node;
        }
        if (tag === 'select') {
            node.tag = tag;
            node.options = Array.from(e.options).slice(0,300).map(o=>text(o.text));
            node.index = e.selectedIndex;
            if (!e.disabled) bind('select');
            return node;
        }
        if (e.matches('a[href],button,summary,input,[role=button],[role=link],[role=tab],[role=menuitem]')) {
            node.tag = tag === 'a' ? 'a' : 'button';
            if (!e.matches(':disabled,[aria-disabled=true]') && (!e.href || /^(https?):/i.test(e.href))) {
                bind('click');
                node.tap = true;
                if (recovery(e)) node.recovery = true;
            }
        }
        node.children = [];
        if (e.matches('input[type=checkbox],input[type=radio]')) node.children.push(e.checked ? '☑' : '☐');
        for (const child of (e.shadowRoot || e).childNodes) {
            if (budget <= 0 || count >= 12000) { truncated = true; break; }
            const item = walk(child, depth+1);
            if (item != null && item !== '') node.children.push(item);
        }
        if (!node.children.length && node.tap) node.children.push(text(buttonText(e) || label() || (tag==='input' ? e.type : 'Open')));
        if (!node.children.length && !['br','hr'].includes(tag)) return null;
        return node;
    }
    const tree = walk(document.body,0);
    // A control that went missing or became disabled must never regain an
    // old action ID if the page shows it again with different semantics.
    for (const [id,{e}] of state.targets)
        if (!targets.has(id) && state.ids.get(e) === id) state.ids.delete(e);
    state.targets = targets;
    state.editors = editors;
    const blocked = Array.from(forms).filter(form=>missingDraft(form,targets)).map(form=>state.ids.get(form));
    return JSON.stringify({tree,truncated,blocked});
}
