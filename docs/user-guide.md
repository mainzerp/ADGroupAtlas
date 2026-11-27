# ADGroupAtlas user guide

## Load a directory snapshot

When served over HTTPS, ADGroupAtlas automatically loads the published `ADGroupAtlas.json` next to the page. Select **Refresh data** to fetch the latest export.

When opening `Web/index.html` as a local file, select **Snapshots → Choose JSON file** and open the JSON produced by the export script. The explorer stays empty until a dataset is loaded. You can download the loaded dataset from **Snapshots → Download JSON**.

The screenshots below were captured with fictional directory data for documentation.

## Explore the graph

**Group explorer** shows group memberships and any resource mappings in the loaded dataset. **OU structure** shows the container hierarchy. **Combined view** overlays memberships on the hierarchy.

Use the search field to find and select an object by name, account name, or distinguished name. Click a node for details and double-click to expand or collapse its branch. Drag the background to pan, scroll to zoom, or select **Fit view**. Select object types in the legend to highlight them.

The sidebar switch turns the navigation into an icon rail. Select it again to restore the labels.

With an [Entra-enabled export](../README.md#optional-microsoft-entra-id-export), the source selector next to search lists groups from local AD, synced groups, or groups visible only on the Entra side of the snapshot. You can also search by email address or user principal name. A matched synced group keeps its local OU and shows **AD + Entra (synced)** in the object inspector. A synced group without a unique local match is labelled accordingly.

![OU hierarchy in light mode with the sidebar collapsed](screenshots/ou-structure.png)

## Inspect and export an object

Select a node to open the object inspector. Its tabs show properties, direct and inherited group memberships, members, or resource mappings, depending on the object. **Export JSON** downloads the selected object and its relationships. **PDF report** opens a printable report.

The **Access** tab displays explicit mappings from the loaded dataset. The standard AD export does not scan share or NTFS ACLs.

![Selected security group with highlighted paths and mapped resources in the Access tab](screenshots/group-access.png)
