/*
 * SCU upload ping
 *
 * Plays a short sound when new intel, a new case or a new document appears,
 * and a different one when someone starts a chat with you or messages you.
 * Everything that makes a sound is also listed under the bell in the page
 * header, and unread chat messages are counted on the SCU Chat button.
 * Loaded by every signed-in page, after the page has created supabaseClient.
 *
 * It asks the database for new records every 20 seconds, using the signed-in
 * officer's own permissions, so nobody is alerted to a record they can't see.
 * Chat messages are also picked up straight away where live updates are on.
 */
(() => {
    'use strict';

    const POLL_MS = 20000;
    // Re-read a little before the newest known record, so a record that was
    // saved slightly out of order is not missed.
    const OVERLAP_MS = 120000;
    // Carry on from the previous page if it was open this recently.
    const RESUME_MS = 120000;
    const SOUND_KEY = 'scuPingSound';
    const PLAYED_KEY = 'scuPingPlayed';
    const MAX_NOTES = 100;
    const FULL_INTEL_ROLES = ['master'];

    if (typeof supabaseClient === 'undefined') {
        console.error('Upload ping: supabaseClient was not found on this page.');
        return;
    }

    let sources = null;
    let stateKey = '';
    let state = {};
    let savedAt = 0;
    // True while catching up on what arrived when no SCU page was open. Those
    // records are listed under the bell without a sound.
    let catchingUp = false;
    let userId = null;
    let memberships = null;
    let polling = false;
    let chatWaiting = false;
    let connectionLost = false;
    let audio = null;
    let button = null;

    /* ---------- storage (may be blocked by the browser) ---------- */

    function read(store, key) {
        try {
            return JSON.parse(window[store].getItem(key));
        } catch {
            return null;
        }
    }

    function write(store, key, value) {
        try {
            window[store].setItem(key, JSON.stringify(value));
        } catch (error) {
            console.warn('Upload ping: could not save state.', error);
        }
    }

    /* ---------- sound ---------- */

    let soundOn = read('localStorage', SOUND_KEY) !== false;

    function soundReady() {
        return Boolean(audio) && audio.state === 'running';
    }

    // Browsers only allow sound after a click or key press on the page.
    function unlockSound() {
        if (!soundOn) return Promise.resolve();
        if (!audio) {
            audio = new AudioContext();
            audio.onstatechange = updateButton;
        }
        return audio.state === 'running' ? Promise.resolve() : audio.resume();
    }

    const UPLOAD_NOTES = [[880, 0], [1318.5, 0.12]];
    const CHAT_NOTES = [[659.3, 0], [659.3, 0.14], [987.8, 0.28]];

    function playPing(notes) {
        notes.forEach(([frequency, delay]) => {
            const start = audio.currentTime + delay;
            const tone = audio.createOscillator();
            const volume = audio.createGain();
            tone.frequency.value = frequency;
            volume.gain.setValueAtTime(0.0001, start);
            volume.gain.exponentialRampToValueAtTime(0.2, start + 0.015);
            volume.gain.exponentialRampToValueAtTime(0.0001, start + 0.4);
            tone.connect(volume).connect(audio.destination);
            tone.start(start);
            tone.stop(start + 0.45);
        });
    }

    // With several SCU tabs open, only the first one to notice plays.
    function claim(keys) {
        const now = Date.now();
        const played = Object.fromEntries(
            Object.entries(read('localStorage', PLAYED_KEY) || {})
                .filter(([, time]) => now - time < 600000)
        );
        const fresh = keys.filter(key => !played[key]);
        fresh.forEach(key => { played[key] = now; });
        write('localStorage', PLAYED_KEY, played);
        return fresh.length > 0;
    }

    /* ---------- button ---------- */

    function addButton() {
        button = document.createElement('button');
        button.type = 'button';
        button.id = 'uploadPingButton';
        button.style.cssText =
            'position:fixed;left:14px;bottom:14px;z-index:900;width:auto;margin:0;' +
            'padding:8px 12px;border-radius:5px;background:#111821;' +
            'font:bold 11px Arial,sans-serif;letter-spacing:.5px;cursor:pointer;';
        button.addEventListener('click', async () => {
            soundOn = !(soundOn && soundReady());
            write('localStorage', SOUND_KEY, soundOn);
            updateButton();
            if (soundOn) {
                await unlockSound();
                playPing(UPLOAD_NOTES);
                updateButton();
            }
        });
        document.body.appendChild(button);
        updateButton();
    }

    function updateButton() {
        if (!button) return;
        let look = ['🔔 SOUND ON', '#86efac', 'You will hear a ping for chat messages and new intel, cases and documents. Click to turn off.'];
        if (!soundOn) {
            look = ['🔕 SOUND OFF', '#9aa7b3', 'Click to hear a ping for chat messages and new intel, cases and documents.'];
        } else if (!soundReady()) {
            look = ['🔔 CLICK TO ENABLE SOUND', '#fcd34d', 'Your browser needs one click on this page before it will play sound.'];
        } else if (connectionLost) {
            look = ['⚠ SOUND: RECONNECTING', '#fca5a5', 'Could not check for new uploads. Trying again.'];
        }
        button.textContent = look[0];
        button.style.color = look[1];
        button.style.border = '1px solid ' + look[1];
        button.title = look[2];
    }

    /* ---------- bell ---------- */

    let notesKey = '';
    let notes = [];
    let bell = null;
    let panel = null;
    let highlighted = new Set();

    // Other SCU tabs share the same list, so always start from the saved copy.
    function changeNotes(change) {
        notes = change(read('localStorage', notesKey) || notes)
            .sort((a, b) => Date.parse(b.at) - Date.parse(a.at))
            .slice(0, MAX_NOTES);
        write('localStorage', notesKey, notes);
        renderBell();
    }

    function addNotes(added) {
        const known = new Set((read('localStorage', notesKey) || notes).map(note => note.key));
        const fresh = added.filter(note => !known.has(note.key));
        if (fresh.length) changeNotes(saved => saved.concat(fresh));
    }

    function markSeen(matches = () => true) {
        if (!notes.some(note => !note.seen && matches(note))) return;
        changeNotes(saved => saved.map(note => matches(note) ? { ...note, seen: true } : note));
    }

    function addBell() {
        const style = document.createElement('style');
        style.textContent = `
            #scuBell{position:relative;flex:none;width:40px;height:38px;margin:0;padding:0;border:1px solid #354554;border-radius:5px;background:#202c38;color:#e8edf2;font-size:17px;line-height:1;cursor:pointer}
            #scuBell:hover{background:#2b3a48}
            #scuBell[data-new]{border-color:#dc2626}
            #scuBell span{position:absolute;top:-8px;right:-8px;min-width:20px;height:20px;padding:0 5px;border-radius:10px;background:#dc2626;color:#fff;font:bold 11px/20px Arial,sans-serif;text-align:center}
            #scuBell span[hidden]{display:none}
            #scuBellGroup{display:flex;align-items:center;gap:12px}
            @media(max-width:600px){
                .scuBellHeader{flex-wrap:wrap;height:auto!important;gap:12px!important}
                .scuBellHeader>:last-child{display:flex;align-items:center;flex-wrap:wrap}
            }
            #scuBellPanel{position:absolute;z-index:950;width:min(360px,calc(100vw - 20px));background:#111821;border:1px solid #354554;border-radius:8px;box-shadow:0 12px 30px rgba(0,0,0,.6);color:#e8edf2;font-family:Arial,sans-serif;text-align:left;overflow:hidden}
            #scuBellPanel[hidden]{display:none}
            #scuBellPanel .top{display:flex;justify-content:space-between;align-items:center;min-height:44px;padding:0 14px;border-bottom:1px solid #293542;font-size:13px;font-weight:bold;letter-spacing:.5px}
            #scuBellPanel .top button{width:auto;margin:0;padding:6px 0;border:0;background:none;color:#93c5fd;font-size:12px;cursor:pointer}
            #scuBellPanel .list{max-height:min(420px,65vh);overflow:auto}
            #scuBellPanel a{display:block;padding:11px 14px;border-left:3px solid transparent;border-bottom:1px solid #202b36;color:inherit;text-decoration:none}
            #scuBellPanel a:hover,#scuBellPanel a:focus-visible{background:#1a2530}
            #scuBellPanel a.new{background:#142333;border-left-color:#3b82f6}
            #scuBellPanel b{display:block;font-size:13px;overflow-wrap:anywhere}
            #scuBellPanel small{display:block;margin-top:4px;color:#9aa7b3;font-size:12px;overflow-wrap:anywhere}
            #scuBellPanel p{margin:0;padding:26px 14px;color:#9aa7b3;font-size:13px;text-align:center}`;
        document.head.appendChild(style);

        bell = document.createElement('button');
        bell.type = 'button';
        bell.id = 'scuBell';
        bell.setAttribute('aria-expanded', 'false');
        bell.append('🔔', document.createElement('span'));
        bell.addEventListener('click', () => panel.hidden ? openPanel() : closePanel());
        placeBell();

        panel = document.createElement('div');
        panel.id = 'scuBellPanel';
        panel.hidden = true;
        panel.setAttribute('role', 'region');
        panel.setAttribute('aria-label', 'Notifications');
        document.body.appendChild(panel);

        document.addEventListener('click', event => {
            // composedPath still works when the click redrew the list.
            const path = event.composedPath();
            if (!path.includes(panel) && !path.includes(bell)) closePanel();
        });
        document.addEventListener('keydown', event => {
            if (event.key === 'Escape' && !panel.hidden) {
                closePanel();
                bell.focus();
            }
        });
        // Coming straight to a case, chat or page deals with its notifications.
        const here = location.pathname.split('/').pop() + location.search;
        markSeen(note => note.href === here);
        window.addEventListener('resize', () => { if (!panel.hidden) positionPanel(); });
        renderBell();
    }

    // Each page has its own header, so sit beside whatever is on its right.
    function placeBell() {
        const header = document.querySelector('header, .header');
        const last = header.lastElementChild;
        header.classList.add('scuBellHeader');
        if (header.children.length > 1 && last.tagName === 'DIV') {
            if (getComputedStyle(last).display !== 'flex') bell.style.marginRight = '12px';
            last.prepend(bell);
            return;
        }
        const group = document.createElement('div');
        group.id = 'scuBellGroup';
        group.append(bell);
        if (header.children.length > 1) {
            last.replaceWith(group);
            group.append(last);
        } else {
            header.style.display = 'flex';
            header.style.justifyContent = 'space-between';
            header.style.alignItems = 'center';
            header.append(group);
        }
    }

    function positionPanel() {
        const box = bell.getBoundingClientRect();
        const width = document.documentElement.clientWidth;
        const left = Math.min(box.right - panel.offsetWidth, width - panel.offsetWidth - 10);
        panel.style.left = Math.max(10, left) + window.scrollX + 'px';
        panel.style.top = box.bottom + 10 + window.scrollY + 'px';
    }

    function openPanel() {
        notes = read('localStorage', notesKey) || notes;
        highlighted = new Set(notes.filter(note => !note.seen).map(note => note.key));
        panel.hidden = false;
        bell.setAttribute('aria-expanded', 'true');
        markSeen();
        renderBell();
        positionPanel();
    }

    function closePanel() {
        if (panel.hidden) return;
        panel.hidden = true;
        bell.setAttribute('aria-expanded', 'false');
        markSeen();
    }

    function timeText(at) {
        const minutes = Math.floor((Date.now() - Date.parse(at)) / 60000);
        if (minutes < 1) return 'Just now';
        if (minutes < 60) return minutes + ' min ago';
        return new Date(at).toLocaleString('en-GB',
            { day: '2-digit', month: 'short', hour: '2-digit', minute: '2-digit' });
    }

    // Several messages from one person in one chat share a line.
    function groupNotes(list) {
        const lines = new Map();
        list.forEach(note => {
            const key = note.group || note.key;
            const line = lines.get(key);
            if (line) {
                line.count += 1;
                line.isNew = line.isNew || isNew(note);
            } else {
                lines.set(key, { ...note, count: 1, isNew: isNew(note) });
            }
        });
        return [...lines.values()];
    }

    function isNew(note) {
        return !note.seen || highlighted.has(note.key);
    }

    function renderBell() {
        if (!bell) return;
        const unseen = notes.filter(note => !note.seen).length;
        const badge = bell.querySelector('span');
        badge.hidden = !unseen;
        badge.textContent = unseen > 99 ? '99+' : unseen;
        bell.toggleAttribute('data-new', unseen > 0);
        bell.title = 'Notifications';
        bell.setAttribute('aria-label', unseen ? `Notifications, ${unseen} new` : 'Notifications');
        if (panel && !panel.hidden) renderPanel();
    }

    function renderPanel() {
        const shown = groupNotes(notes.filter(note => !note.cleared));
        const top = document.createElement('div');
        top.className = 'top';
        top.append('NOTIFICATIONS');
        if (shown.length) {
            const clear = document.createElement('button');
            clear.type = 'button';
            clear.textContent = 'Clear all';
            // Kept but hidden, so another open tab does not add them again.
            clear.addEventListener('click', () =>
                changeNotes(saved => saved.map(note => ({ ...note, seen: true, cleared: true }))));
            top.append(clear);
        }

        const list = document.createElement('div');
        list.className = 'list';
        shown.forEach(note => {
            const link = document.createElement('a');
            link.href = note.href;
            link.classList.toggle('new', note.isNew);
            const title = document.createElement('b');
            title.textContent = note.count > 1 ? `${note.count} messages from ${note.from}` : note.title;
            const detail = document.createElement('small');
            detail.textContent = [note.text, timeText(note.at)].filter(Boolean).join(' • ');
            link.append(title, detail);
            list.append(link);
        });
        if (!shown.length) {
            const empty = document.createElement('p');
            empty.textContent = 'No notifications yet.';
            list.append(empty);
        }
        panel.replaceChildren(top, list);
    }

    /* ---------- what each notification says ---------- */

    // A failed lookup only costs the name, not the notification.
    async function lookUp(table, columns, ids) {
        const wanted = [...new Set(ids.filter(Boolean))];
        if (!wanted.length) return new Map();
        const { data, error } = await supabaseClient.from(table).select(columns).in('id', wanted);
        if (error) console.warn('Upload ping: could not load names from ' + table + '.', error);
        return new Map((data || []).map(row => [row.id, row]));
    }

    async function describe(added) {
        const messages = added.filter(item => item.name === 'chat-message');
        const chats = added.filter(item => item.name === 'chat-room');
        const [people, rooms, mine] = await Promise.all([
            lookUp('officers', 'id, full_name, callsign',
                [...messages.map(item => item.row.sender_id), ...chats.map(item => item.row.created_by)]),
            lookUp('chat_rooms', 'id, name, room_type', messages.map(item => item.row.room_id)),
            messages.length ? myRooms() : []
        ]);
        const person = id => {
            const officer = people.get(id);
            if (!officer) return 'An SCU officer';
            return officer.full_name + (officer.callsign ? ` (${officer.callsign})` : '');
        };
        const chatLink = id => 'chat.html?room=' + encodeURIComponent(id);
        const readUpTo = new Map(mine.map(row => [row.room_id, Date.parse(row.last_read_at)]));
        const sentToMe = new Set(added.filter(item => item.name === 'my-intel')
            .map(item => item.row.intel_group_id || item.row.id));

        const write = {
            'case': row => ({
                title: 'New case: ' + (row.case_name || 'Untitled case'),
                text: row.case_number,
                href: 'case.html?id=' + encodeURIComponent(row.id)
            }),
            'document': row => ({ title: 'New document: ' + (row.title || 'Untitled document'), href: 'documents.html' }),
            'my-intel': row => ({ title: 'New intel for you', text: row.intel_type, href: 'intel.html' }),
            'intel': row => ({ title: 'New intel', text: row.intel_type, href: 'intel.html' }),
            'non-scu-intel': row => ({ title: 'New non-SCU intel', text: row.intel_type, href: 'intel.html' }),
            'chat-room': row => ({
                title: row.room_type === 'group'
                    ? 'You were added to ' + (row.name || 'a group chat')
                    : person(row.created_by) + ' started a chat with you',
                text: 'SCU Chat',
                href: chatLink(row.id),
                room: row.id
            }),
            'chat-message': row => {
                const room = rooms.get(row.room_id);
                return {
                    title: 'Message from ' + person(row.sender_id),
                    from: person(row.sender_id),
                    text: room && room.room_type === 'group' ? room.name : 'Private chat',
                    href: chatLink(row.room_id),
                    room: row.room_id,
                    group: 'chat:' + row.room_id + ':' + row.sender_id,
                    // Already read on another computer while this one was off.
                    seen: catchingUp && Date.parse(row.created_at) <= readUpTo.get(row.room_id)
                };
            }
        };
        return added
            .filter(item => !(item.name === 'intel' && sentToMe.has(item.row.intel_group_id || item.row.id)))
            .map(item => ({ seen: false, key: item.key, at: item.at, ...write[item.name](item.row) }));
    }

    /* ---------- unread count on the SCU Chat button ---------- */

    async function updateUnread() {
        const badge = document.getElementById('chatUnreadBadge');
        if (!badge) return;

        const unread = (await myRooms())
            .filter(row => row.last_read_at)
            .map(row => `and(room_id.eq.${row.room_id},created_at.gt."${row.last_read_at}")`);
        // In batches, so the web address does not get too long.
        const batches = [];
        while (unread.length) batches.push(unread.splice(0, 30).join(','));
        const counts = await Promise.all(batches.map(async batch => {
            const { count, error } = await supabaseClient
                .from('chat_messages')
                .select('id', { count: 'exact', head: true })
                .neq('sender_id', userId)
                .or(batch);
            if (error) throw error;
            return count;
        }));

        const total = counts.reduce((sum, count) => sum + count, 0);
        badge.textContent = total > 99 ? '99+' : total;
        badge.style.display = total ? 'inline-block' : 'none';
        badge.parentElement.setAttribute('aria-label',
            total ? `Open SCU Chat, ${total} unread` : 'Open SCU Chat');
    }

    /* ---------- checking for new records ---------- */

    function recent(table, columns, adjust = query => query) {
        return cursor => {
            let query = adjust(supabaseClient.from(table).select(columns));
            if (cursor) {
                query = query.gte('created_at', new Date(Date.parse(cursor) - OVERLAP_MS).toISOString());
            }
            return query.order('created_at', { ascending: false }).limit(200);
        };
    }

    // Chats this officer is in, leaving out ones they can only look in on.
    // Asked for once per check.
    function myRooms() {
        if (!memberships) {
            memberships = supabaseClient
                .from('chat_room_members')
                .select('room_id, last_read_at')
                .eq('user_id', userId)
                .eq('observer', false)
                .then(({ data, error }) => {
                    if (error) throw error;
                    return data;
                });
        }
        return memberships;
    }

    async function myRoomIds() {
        return (await myRooms()).map(row => row.room_id);
    }

    function buildSources(role) {
        const chats = [
            // Being added to a chat, compared by id because the chat may be old.
            {
                name: 'chat-room',
                load: async () => supabaseClient
                    .from('chat_rooms')
                    .select('id, name, room_type, created_by, created_at')
                    .in('id', await myRoomIds())
                    .neq('created_by', userId)
                    .order('created_at', { ascending: false })
            },
            {
                name: 'chat-message',
                load: async cursor => {
                    const roomIds = await myRoomIds();
                    return recent('chat_messages', 'id, room_id, sender_id, created_at',
                        query => query.in('room_id', roomIds).neq('sender_id', userId))(cursor);
                }
            }
        ];
        // Probationary officers only get notifications for their chats.
        if (role === 'probationary') return chats;

        const list = [
            ...chats,
            { name: 'case', load: recent('cases', 'id, case_name, case_number, created_at') },
            { name: 'document', load: recent('documents', 'id, title, created_at') },
            // Reassigned intel keeps its original date, so an officer's own
            // intel is compared by id instead of by date.
            {
                name: 'my-intel',
                load: () => supabaseClient
                    .from('intel_submissions')
                    .select('id, intel_group_id, intel_type, created_at')
                    .eq('recipient_id', userId)
                    .order('created_at', { ascending: false })
            }
        ];
        if (FULL_INTEL_ROLES.includes(role)) {
            list.push(
                // One submission makes a row per recipient; count it once.
                {
                    name: 'intel',
                    load: recent('intel_submissions', 'id, intel_group_id, intel_type, created_at'),
                    id: row => row.intel_group_id || row.id
                },
                {
                    name: 'non-scu-intel',
                    load: recent('non_scu_intel_submissions', 'id, intel_type, created_at',
                        query => query.eq('status', 'unassigned'))
                }
            );
        }
        return list;
    }

    // Returns false when this person should not get pings.
    async function start() {
        const { data: { session }, error: sessionError } = await supabaseClient.auth.getSession();
        if (sessionError) throw sessionError;
        if (!session) return false;

        const { data: officer, error } = await supabaseClient
            .from('officers')
            .select('role, active')
            .eq('id', session.user.id)
            .single();
        if (error) throw error;

        const role = String(officer.role || '').trim().toLowerCase();
        if (officer.active !== true) return false;

        userId = session.user.id;
        stateKey = 'scuPingState:' + userId;
        notesKey = 'scuNotifications:' + userId;
        notes = read('localStorage', notesKey) || [];

        let saved = read('sessionStorage', stateKey);
        if (!saved || Date.now() - saved.savedAt >= RESUME_MS) saved = read('localStorage', stateKey);
        if (saved) {
            state = saved.sources;
            savedAt = saved.savedAt;
            catchingUp = Date.now() - savedAt >= RESUME_MS;
        }

        sources = buildSources(role);
        listenForMessages();
        addBell();
        addButton();
        unlockSound().catch(() => {});
        return true;
    }

    function listenForMessages() {
        supabaseClient
            .channel('scu-ping-chat-' + userId)
            .on('postgres_changes', { event: 'INSERT', schema: 'public', table: 'chat_messages' },
                change => {
                    if (change.new.sender_id !== userId) poll(true);
                })
            .subscribe();
    }

    function isChat(name) {
        return name.startsWith('chat-');
    }

    // Returns the records that were not there on the last check.
    async function check(source) {
        const before = state[source.name];
        const { data, error } = await source.load(before && before.cursor);
        if (error) throw error;

        const idOf = row => String(source.id ? source.id(row) : row.id);
        const ids = data.map(idOf);
        const newest = data.length ? data[0].created_at : null;
        state[source.name] = {
            ids,
            cursor: before && (!newest || Date.parse(newest) < Date.parse(before.cursor))
                ? before.cursor
                : newest
        };
        if (!before) return [];
        const known = new Set(before.ids);
        const added = new Map();
        data.forEach(row => {
            const id = idOf(row);
            if (known.has(id) || added.has(id)) return;
            // Reassigned intel and older chats are new to this officer now.
            const isRecent = Date.parse(row.created_at) > savedAt - OVERLAP_MS;
            added.set(id, {
                name: source.name,
                key: source.name + ':' + id,
                row,
                at: isRecent ? row.created_at : new Date().toISOString()
            });
        });
        return [...added.values()];
    }

    async function poll(chatOnly = false) {
        if (polling) {
            if (chatOnly) chatWaiting = true;
            return;
        }
        polling = true;
        memberships = null;
        try {
            if (!sources && !(await start())) {
                stopTimer();
                return;
            }
            const due = chatOnly ? sources.filter(source => isChat(source.name)) : sources;
            const results = await Promise.allSettled(due.map(check));
            results.forEach((result, index) => {
                if (result.status === 'rejected') {
                    console.warn('Upload ping: could not check ' + due[index].name + '.', result.reason);
                }
            });
            connectionLost = results.every(result => result.status === 'rejected');

            const added = results.flatMap(result => result.value || []);
            if (added.length && !catchingUp && soundOn && soundReady() && claim(added.map(item => item.key))) {
                playPing(added.some(item => isChat(item.name)) ? CHAT_NOTES : UPLOAD_NOTES);
            }
            if (added.length) addNotes(await describe(added));

            // Saved last, so leaving the page part-way does not lose a notification.
            if (!connectionLost) {
                savedAt = Date.now();
                write('sessionStorage', stateKey, { savedAt, sources: state });
                write('localStorage', stateKey, { savedAt, sources: state });
                if (!chatOnly) {
                    catchingUp = false;
                    // The dashboard refreshes its intel numbers on this.
                    window.dispatchEvent(new Event('scu-checked'));
                }
                await updateUnread();
            }
        } catch (error) {
            console.warn('Upload ping: could not finish checking, trying again shortly.', error);
        } finally {
            polling = false;
            updateButton();
            if (chatWaiting) {
                chatWaiting = false;
                poll(true);
            }
        }
    }

    /* ---------- timer ---------- */

    // Browsers slow down normal timers in background tabs, but not ones that
    // run in a worker.
    let stopTimer = () => {};

    function startTimer() {
        try {
            const url = URL.createObjectURL(new Blob(
                ['setInterval(() => postMessage(0), ' + POLL_MS + ')'],
                { type: 'text/javascript' }
            ));
            const worker = new Worker(url);
            worker.onmessage = () => poll();
            stopTimer = () => worker.terminate();
        } catch {
            const timer = setInterval(() => poll(), POLL_MS);
            stopTimer = () => clearInterval(timer);
        }
    }

    ['click', 'keydown'].forEach(type => {
        document.addEventListener(type, event => {
            if (button && !button.contains(event.target)) unlockSound().catch(() => {});
        }, true);
    });

    // Opening a chat deals with its notifications.
    window.addEventListener('scu-chat-opened', event => {
        if (bell) markSeen(note => note.room === event.detail);
    });

    document.addEventListener('visibilitychange', () => {
        if (!document.hidden && sources) poll(true);
    });

    // Turning sound on or off, and the bell's list, apply to every open SCU tab.
    window.addEventListener('storage', event => {
        if (bell && event.key === notesKey) {
            notes = read('localStorage', notesKey) || [];
            renderBell();
            poll(true);
            return;
        }
        if (event.key !== SOUND_KEY) return;
        soundOn = read('localStorage', SOUND_KEY) !== false;
        unlockSound().catch(() => {});
        updateButton();
    });

    startTimer();
    poll();
})();
