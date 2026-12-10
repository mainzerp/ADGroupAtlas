# ADGroupAtlas user guide

## Load a directory snapshot

When served over HTTPS, ADGroupAtlas automatically loads the published `ADGroupAtlas.json` next to the page. Select **Refresh data** to fetch the latest export.

When opening `Web/index.html` as a local file, select **Snapshots → Choose JSON file** and open the JSON produced by the export script. The explorer stays empty until a dataset is loaded. You can download the loaded dataset from **Snapshots → Download JSON**.

The screenshots below were captured with fictional directory data for documentation.

## Explore the graph

**Group explorer** shows group memberships and any resource mappings in the loaded dataset. **OU structure** shows the container hierarchy. **Combined view** overlays memberships on the hierarchy.

Use the search field to find and select an object by name, account name, or distinguished name. The map reads from left to right: each object's children sit to its right, and long lists of siblings wrap into columns. Select an object to highlight both directions: everything above it (the groups or OUs it inherits from) and everything below it (the members or contained objects it passes on to). For a domain or OU that is its whole containment chain; everything else is dimmed. Click a node for details and double-click to expand or collapse its branch. In **Group explorer** every group lists all of its direct members, so a user appears under each group it belongs to. A nested group unfolds its own members at every place it appears, except inside itself when groups are nested in a circle. If that would put more than 6,000 boxes on the map (for example the whole directory with users), a nested group unfolds only at its first place; further places show it with a dashed border and ↗ count, and double-clicking such a copy jumps to the place where it is unfolded. Group explorer starts with all groups expanded; OU structure and Combined view start with the OUs that hold further OUs expanded. In Combined view, memberships are drawn as paler lines until you select an object.

The **Object types** panel groups the types into **Local AD groups**, **Entra groups** (only with an Entra export) and **Other objects**. Click the panel title to fold the whole panel, or a group heading to fold just that group; the heading shows how many objects of that group are on the map and how many types you selected in it. The folded state is remembered in the browser.

To draw a tree of certain object types only, select them under **Object types** and tick **Build tree from selected types only**. For example, select the distribution group types to see just the distribution groups and how they nest. Objects of other types are left out; their members move up to the nearest shown parent and are linked with a dotted line. In OU structure and Combined view, the OUs that hold a match stay in place as the frame. **Clear selection** removes the types again.

**Export PNG** downloads the whole current map, not just the visible part, as an image in the light theme. **Export PDF** opens the same image in a new window; choose **Print / Save as PDF** there. Very large maps are scaled down to stay within browser limits, so filter by type or hide users for a readable export. Drag the background to pan, scroll to zoom, or select **Fit view**. Select object types in the legend to highlight them.

The sidebar switch turns the navigation into an icon rail. Select it again to restore the labels.

With an [Entra-enabled export](../README.md#optional-microsoft-entra-id-export), the source selector next to search lists groups from local AD, synced groups, or groups visible only on the Entra side of the snapshot. You can also search by email address or user principal name. A matched synced group keeps its local OU and shows **AD + Entra (synced)** in the object inspector. A synced group without a unique local match is labelled accordingly.

![OU hierarchy in light mode with the sidebar collapsed](screenshots/ou-structure.png)

## Large directories

Every branch is open at the start, so all users and group members are on the map. Large maps open at a readable zoom at the top left; **Fit view** shows the whole map. Boxes outside the visible area are not drawn, and below about 30 % zoom the map is drawn without labels, so panning and zooming stay fast. Double-click a box to close its branch if you want a smaller map.

## Inspect and export an object

Select a node to open the object inspector; it appears over the map only while an object is selected, so the map always uses the whole area; close it with × or by clicking the background. Its tabs show properties, direct and inherited group memberships, members, or resource mappings, depending on the object. **Export JSON** downloads the selected object and its relationships. **PDF report** opens a printable report.

The **Access** tab displays explicit mappings from the loaded dataset. The standard AD export does not scan share or NTFS ACLs.

![Selected security group with highlighted paths and mapped resources in the Access tab](screenshots/group-access.png)
