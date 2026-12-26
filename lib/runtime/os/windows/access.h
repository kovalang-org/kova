// Permission bits on Windows, which has lists of who may do what. A mode is a ceiling: what is made is never open wider
// than it says. Of the bits, those that both the group and everyone else have count:
// - without the one to read, the file is its user's alone;
// - without the one to write, it takes its folder's rules, less the right of others to write or remove it;
// - with both, it takes its folder's rules, as a file made by any other program does.
// Others are all but the user, the system and the administrators, who can take what they like. A list of the file's
// own no longer follows its folder's.
//
// Of the user's own bits only a file's to write counts: with no bit to write at all it is read-only. That is an
// attribute, and all that `stat` shows of a mode.

enum kova_ceiling { KOVA_AS_FOLDER, KOVA_OTHERS_READ, KOVA_PRIVATE };

static enum kova_ceiling kova_mode_ceiling(uint32_t mode) {
    const uint32_t others = mode & mode >> 3;
    return !(others & 4) ? KOVA_PRIVATE : !(others & 2) ? KOVA_OTHERS_READ : KOVA_AS_FOLDER;
}

static ULONG kova_mode_attributes(uint32_t mode) {
    return mode & 0222 ? FILE_ATTRIBUTE_NORMAL : FILE_ATTRIBUTE_READONLY;
}

struct kova_user {
    _Alignas(8) uint8_t token[sizeof(TOKEN_USER) + SECURITY_MAX_SID_SIZE];
};

static PSID kova_user_sid(struct kova_user *u) {
    DWORD n;
    return GetTokenInformation(GetCurrentProcessToken(), TokenUser, u->token, sizeof u->token, &n) ? ((TOKEN_USER *)(void *)u->token)->User.Sid : NULL;
}

// Whose something is that has the rules `old`, or that is about to be made where that is NULL: this user, unless `old`
// names another. What an administrator makes, Windows may give to all of them.
static PSID kova_rules_user(struct kova_user *u, PSECURITY_DESCRIPTOR old) {
    PSID owner = NULL;
    BOOL by_default;
    const bool other = old != NULL && GetSecurityDescriptorOwner(old, &owner, &by_default) && owner != NULL && !IsWellKnownSid(owner, WinBuiltinAdministratorsSid);
    return other ? owner : kova_user_sid(u);
}

// What a new file or directory is made with, or an old one given: `sd` is NULL for its folder's rules. `folder` is
// Windows' own copy of those, changed.
struct kova_rules {
    PSECURITY_DESCRIPTOR sd;
    PSECURITY_DESCRIPTOR folder;
    ACL *longer; // `folder`'s list with one more rule
    SECURITY_DESCRIPTOR own;
    struct kova_user user;
    _Alignas(8) uint8_t acl[sizeof(ACL) + sizeof(ACCESS_ALLOWED_ACE) + SECURITY_MAX_SID_SIZE];
};

static void kova_rules_free(struct kova_rules *r) {
    free(r->longer);
    if (r->folder != NULL) (void)DestroyPrivateObjectSecurity(&r->folder);
}

// Whether the file system `h` is on keeps such lists: FAT and exFAT don't.
static bool kova_keeps_rules(HANDLE h) {
    DWORD flags = 0;
    return GetVolumeInformationByHandleW(h, NULL, 0, NULL, NULL, &flags, NULL, 0) && flags & FILE_PERSISTENT_ACLS;
}

static bool kova_rules_own(struct kova_rules *r, ACL *list) {
    r->sd = &r->own;
    return InitializeSecurityDescriptor(r->sd, SECURITY_DESCRIPTOR_REVISION) && SetSecurityDescriptorDacl(r->sd, TRUE, list, FALSE) &&
           SetSecurityDescriptorControl(r->sd, SE_DACL_PROTECTED, SE_DACL_PROTECTED);
}

static bool kova_rules_private(struct kova_rules *r, PSID sid, bool dir) {
    ACL *const list = (void *)r->acl;
    return sid != NULL && InitializeAcl(list, sizeof r->acl, ACL_REVISION) &&
           AddAccessAllowedAceEx(list, ACL_REVISION, dir ? OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE : 0, FILE_ALL_ACCESS, sid) &&
           kova_rules_own(r, list);
}

// The security descriptor of `h`, which was opened to read it, by `free`; NULL with Windows' failure kept.
static PSECURITY_DESCRIPTOR kova_rules_of(HANDLE h, const char *at) {
    const SECURITY_INFORMATION all = OWNER_SECURITY_INFORMATION | GROUP_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION;
    for (DWORD room = 1024;;) {
        const PSECURITY_DESCRIPTOR sd = kova_alloc(room, at);
        if (GetKernelObjectSecurity(h, all, sd, room, &room)) return sd;
        const DWORD e = GetLastError();
        free(sd);
        SetLastError(e);
        if (e != ERROR_INSUFFICIENT_BUFFER) return NULL;
    }
}

// Takes from every rule of `list` that lets someone in, but `self`, the system and the administrators, the right to
// write a file or to change a directory. Removal is one: a directory hands the right on, and who has it for a file needs none
// for the directory. Whether it took any.
static bool kova_rules_unwrite(ACL *list, PSID self) {
    const ACCESS_MASK writes = FILE_WRITE_DATA | FILE_APPEND_DATA | FILE_WRITE_EA | FILE_WRITE_ATTRIBUTES | FILE_DELETE_CHILD | DELETE | WRITE_DAC | WRITE_OWNER;
    bool took = false;
    for (DWORD i = 0; i < list->AceCount; i++) {
        void *found;
        if (!GetAce(list, i, &found)) return true;
        ACCESS_ALLOWED_ACE *const rule = found;
        const BYTE kind = rule->Header.AceType;
        const bool plain = kind == ACCESS_ALLOWED_ACE_TYPE || kind == ACCESS_ALLOWED_CALLBACK_ACE_TYPE;
        // Those of a directory service, which a file may have too, keep the user elsewhere: whoever it is, it is another.
        if (!plain && kind != ACCESS_ALLOWED_OBJECT_ACE_TYPE && kind != ACCESS_ALLOWED_CALLBACK_OBJECT_ACE_TYPE) continue;
        const PSID sid = (PSID)&rule->SidStart;
        if (plain && (EqualSid(sid, self) || IsWellKnownSid(sid, WinLocalSystemSid) || IsWellKnownSid(sid, WinBuiltinAdministratorsSid) ||
            IsWellKnownSid(sid, WinCreatorOwnerSid) || IsWellKnownSid(sid, WinCreatorOwnerRightsSid))) continue;
        ACCESS_MASK mask = rule->Mask;
        if (mask & GENERIC_ALL) mask = (mask & ~(ACCESS_MASK)GENERIC_ALL) | GENERIC_READ | GENERIC_EXECUTE;
        mask &= ~(writes | GENERIC_WRITE);
        took = took || mask != rule->Mask;
        rule->Mask = mask;
    }
    // The list is then the file's own.
    for (DWORD i = 0; took && i < list->AceCount; i++) {
        void *rule;
        if (GetAce(list, i, &rule)) ((ACE_HEADER *)rule)->AceFlags &= (BYTE)~INHERITED_ACE;
    }
    return took;
}

// `list`, whose rights to write were taken, with a rule that keeps them for the user: it may have had them only as one of
// all those it named.
static bool kova_rules_unwritten(struct kova_rules *r, ACL *list, PSID sid, bool dir, const char *at) {
    const DWORD room = list->AclSize + (DWORD)(sizeof(ACCESS_ALLOWED_ACE) + SECURITY_MAX_SID_SIZE);
    if (room > 0xffff) {
        SetLastError(ERROR_INVALID_ACL);
        return false;
    }
    ACL *const longer = r->longer = kova_alloc(room, at);
    memcpy(longer, list, list->AclSize);
    longer->AclSize = (WORD)room;
    return AddAccessAllowedAceEx(longer, longer->AclRevision, dir ? OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE : 0, FILE_ALL_ACCESS, sid) &&
           kova_rules_own(r, longer);
}

// The rules that Windows gives something in the directory whose rules are `above`, into `r->folder`: beside the folder's, those
// of `held` that aren't a folder's. It is `held`'s owner's, or for a NULL this user's.
static bool kova_rules_inherit(struct kova_rules *r, PSECURITY_DESCRIPTOR above, PSECURITY_DESCRIPTOR held, bool dir) {
    GENERIC_MAPPING files = {FILE_GENERIC_READ, FILE_GENERIC_WRITE, FILE_GENERIC_EXECUTE, FILE_ALL_ACCESS};
    HANDLE token;
    // With a creator descriptor, even just an owner, CreatePrivateObjectSecurityEx needs to duplicate the primary
    // token to enforce a folder's OWNER RIGHTS rules.
    const DWORD access = TOKEN_QUERY | (held != NULL ? TOKEN_DUPLICATE : 0);
    if (!OpenProcessToken(GetCurrentProcess(), access, &token)) {
        // A token may allow only queries. Let Windows decide whether these rules need more.
        if (held == NULL || GetLastError() != ERROR_ACCESS_DENIED || !OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return false;
    }
    const BOOL ok = CreatePrivateObjectSecurityEx(above, held, &r->folder, NULL, dir, SEF_DACL_AUTO_INHERIT | SEF_AVOID_PRIVILEGE_CHECK | SEF_AVOID_OWNER_CHECK, token, &files);
    const DWORD e = GetLastError();
    CloseHandle(token);
    SetLastError(e);
    return ok;
}

// The rules of something in the directory `in`, opened with `READ_CONTROL`, under the ceiling: 0, or the failure.
// `old` has what it has now; NULL: it is about to be made, when Windows itself gives it its folder's rules, for a NULL
// `sd`. By `kova_rules_free`, after a failure too.
static uint8_t kova_rules_new(struct kova_rules *r, HANDLE in, enum kova_ceiling ceiling, bool dir, PSECURITY_DESCRIPTOR old, const char *at) {
    r->sd = NULL;
    r->folder = NULL;
    r->longer = NULL;
    if (old == NULL && ceiling == KOVA_AS_FOLDER) return 0;
    // What nobody would keep to is no success.
    if (!kova_keeps_rules(in)) return ceiling == KOVA_PRIVATE ? 4 : 0;
    const PSID user = kova_rules_user(&r->user, old);
    if (user == NULL) return kova_os_failure((kova_sys_error)GetLastError());
    if (ceiling == KOVA_PRIVATE) return kova_rules_private(r, user, dir) ? 0 : kova_os_failure((kova_sys_error)GetLastError());
    const PSECURITY_DESCRIPTOR above = kova_rules_of(in, at);
    if (above == NULL) return kova_os_failure((kova_sys_error)GetLastError());
    // Its owner alone, so that a rule for whoever makes a file is that one's.
    SECURITY_DESCRIPTOR owner;
    BOOL has = FALSE, by_default;
    ACL *list = NULL;
    bool ok = InitializeSecurityDescriptor(&owner, SECURITY_DESCRIPTOR_REVISION) && SetSecurityDescriptorOwner(&owner, user, FALSE) &&
              kova_rules_inherit(r, above, old == NULL ? NULL : &owner, dir) && GetSecurityDescriptorDacl(r->folder, &has, &list, &by_default);
    // No list at all lets everyone do everything.
    if (ok && (!has || list == NULL)) ok = kova_rules_private(r, user, dir);
    // Where nobody else could write, as in a user's own folders, the file stays its folder's.
    else if (ok && ceiling == KOVA_OTHERS_READ && kova_rules_unwrite(list, user)) ok = kova_rules_unwritten(r, list, user, dir, at);
    else if (ok && old != NULL) r->sd = r->folder;
    const DWORD e = ok ? 0 : GetLastError();
    free(above);
    return ok ? 0 : kova_os_failure((kova_sys_error)e);
}

// Gives `h`, opened with `WRITE_DAC`, the list of `sd`, and whether that follows its folder's.
static uint8_t kova_rules_set(HANDLE h, PSECURITY_DESCRIPTOR sd) {
    SECURITY_DESCRIPTOR_CONTROL how;
    DWORD revision;
    // Windows keeps the mark of a list that does only where it is asked to.
    if (GetSecurityDescriptorControl(sd, &how, &revision) && how & SE_DACL_AUTO_INHERITED)
        (void)SetSecurityDescriptorControl(sd, SE_DACL_AUTO_INHERIT_REQ, SE_DACL_AUTO_INHERIT_REQ);
    return SetKernelObjectSecurity(h, DACL_SECURITY_INFORMATION, sd) ? 0 : kova_os_failure((kova_sys_error)GetLastError());
}
