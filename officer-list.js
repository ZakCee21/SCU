/*
 * Who appears in the officer lists on case access, new case, intel and submit intel.
 *
 * Every active Head of SCU, Assistant Head of SCU, Detective Supervisor and
 * Detective is listed. This goes by the role set on the Officers page, not by
 * the Rank box, which anyone in Command can type freely into.
 * GOV, High Command and Probationary officers are not in these lists.
 */
const SCU_LIST_TITLES = ['Head of SCU', 'Assistant Head of SCU', 'Detective Supervisor', 'Detective'];

// The title to show for an officer, or '' if they do not belong in the lists.
function scuListTitle(officer) {
    const clean = value => String(value || '').trim().toLowerCase();
    const role = clean(officer.role);

    if (role === 'supervisor') return 'Detective Supervisor';
    if (role === 'officer') return 'Detective';
    if (role !== 'master') return '';

    const title = clean(officer.portal_title) || clean(officer.rank);
    return SCU_LIST_TITLES.slice(0, 2).find(head => head.toLowerCase() === title) || '';
}

// Officers for the lists, highest role first, then by name. Each gets a listTitle.
function scuListOfficers(officers) {
    return (officers || [])
        .map(officer => ({ ...officer, listTitle: scuListTitle(officer) }))
        .filter(officer => officer.listTitle)
        .sort((a, b) =>
            SCU_LIST_TITLES.indexOf(a.listTitle) - SCU_LIST_TITLES.indexOf(b.listTitle) ||
            String(a.full_name || '').trim().localeCompare(
                String(b.full_name || '').trim(), undefined, { sensitivity: 'base' }));
}
