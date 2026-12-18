# Changelog

Each release has a section here; the release workflow publishes that section as the release notes.

## 1.0.0

The first release.

- **User Lookup**: search by name, username or email; see whether an account is enabled, locked out, and when its password expires; unlock, enable or disable, reset the password, and toggle "must change password at next logon".
- **Computer Lookup**: search by name, DNS name or description; see whether a computer account is enabled, its operating system and roughly when it last logged on; enable or disable it; add it to groups and take it out of them; send it to Port Test.
- **Attribute editor**, on users and computers: every attribute an account can have, with the ones you may not change marked read-only. Text, links to other objects, TRUE/FALSE and numbers can be edited; each change is confirmed first.
- **Group Lookup**: search that matches words anywhere in a group's name; view and export members, optionally including nested ones; combine groups from several searches into one de-duplicated export; add several people or computers to a group at once, and remove members.
- **Group membership from the account's side**: the Groups tab of a user or computer lists its groups, primary group included, takes it out of the ones selected, and adds it to others.
- **Browse OUs**: the directory's containers as a tree, with the sub-containers, users, computers and groups of the selected one beside it. Drill down from either side, open an object on its own page, and pin containers for quick access.
- **Port Test**: check which TCP ports answer on one or more computers, several at once.
- **Network Adapters**: how this computer's adapters are set up, and changing them with administrator rights: DHCP or a fixed address, DNS servers, and switching an adapter off and on.
- **Domain controller**: the title line shows which DC is answering and follows it when Windows switches; a pick-list lets you choose a specific one.
- **Password Generator**.
- Dark, terminal-style theme with panes that can be resized by dragging the dividers between them. Talks plain LDAP, so RSAT is not needed.
