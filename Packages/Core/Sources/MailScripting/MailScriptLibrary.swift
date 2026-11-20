/// The one AppleScript library that talks to Mail (decisions 0002, 0006, 0012; PRD §6).
///
/// Rules this source obeys, and tests enforce:
/// - It is a single constant. No value is ever interpolated into it; every value reaches a handler as an Apple
///   event parameter (see `AppleScriptExecutor`).
/// - Each public handler is one `ScriptHandler` case, and takes `timeoutSeconds` first.
/// - Every handler returns a list whose first item is a status string; the rest depends on the status.
/// - Handlers never return object specifiers, only strings, integers, booleans, `missing value` and lists.
/// - Nothing is deleted permanently. Removal moves to a Trash mailbox; only empty mailboxes are deleted.
///
/// Reference shapes passed in: a mailbox ref is `{accountID, {pathComponent, ...}}`; a message ref is
/// `{accountID, {pathComponent, ...}, messageIDHeader}` with the header unbracketed. An empty list means "none".
public enum MailScriptLibrary {
    public static let source = #"""
        -- Apple Mail MCP script library. Compile-only checked offline; executed only by the agent against Mail.

        on resolveFiles(paths)
        	set resolved to {}
        	repeat with i from 1 to count of paths
        		try
        			set end of resolved to ((POSIX file (item i of paths)) as alias)
        		on error
        			return {false, i}
        		end try
        	end repeat
        	return {true, resolved}
        end resolveFiles

        on findAccount(accountID)
        	tell application id "com.apple.mail"
        		set found to (every account whose id is accountID)
        	end tell
        	if (count of found) is 0 then return missing value
        	return item 1 of found
        end findAccount

        -- An empty account ID means On My Mac: Mail's top-level local mailboxes, which belong to no account.
        on findMailbox(mboxRef)
        	set comps to item 2 of mboxRef
        	if (item 1 of mboxRef) is "" then
        		set walker to missing value
        	else
        		set walker to my findAccount(item 1 of mboxRef)
        		if walker is missing value then return missing value
        	end if
        	repeat with i from 1 to count of comps
        		set leaf to item i of comps
        		tell application id "com.apple.mail"
        			if walker is missing value then
        				set kids to (every mailbox whose name is leaf)
        			else
        				set kids to (every mailbox of walker whose name is leaf)
        			end if
        		end tell
                if (count of kids) is not 1 then return missing value
        		set walker to item 1 of kids
        	end repeat
        	return walker
        end findMailbox

        on findMessages(mbx, headerID)
        	tell application id "com.apple.mail"
        		-- IMAP moves leave a copy marked deleted in the source until Mail syncs; it is never a target or a count.
        		set hits to (every message of mbx whose message id is headerID and deleted status is false)
        		if (count of hits) is 0 then set hits to (every message of mbx whose message id is ("<" & headerID & ">") and deleted status is false)
        	end tell
        	return hits
        end findMessages

        -- Returns {status, mailbox, message}. status: ok, mailbox_not_found, not_found, ambiguous.
        on resolveMessage(msgRef)
        	set mbx to my findMailbox({item 1 of msgRef, item 2 of msgRef})
        	if mbx is missing value then return {"mailbox_not_found", missing value, missing value}
        	set hits to my findMessages(mbx, item 3 of msgRef)
        	if (count of hits) is 0 then return {"not_found", mbx, missing value}
        	if (count of hits) > 1 then return {"ambiguous", mbx, missing value}
        	return {"ok", mbx, item 1 of hits}
        end resolveMessage

        on trashTarget(trashRef)
        	if (count of trashRef) is 0 then
        		tell application id "com.apple.mail"
        			return trash mailbox
        		end tell
        	end if
        	return my findMailbox(trashRef)
        end trashTarget

        on flagsOf(msg)
        	tell application id "com.apple.mail"
        		return {read status of msg, flagged status of msg, flag index of msg, junk mail status of msg}
        	end tell
        end flagsOf

        on pairsOf(recipientList)
        	set out to {}
        	repeat with i from 1 to count of recipientList
        		tell application id "com.apple.mail"
        			set r to item i of recipientList
        			set displayName to name of r
        			set emailAddress to address of r
        		end tell
        		if displayName is missing value then set displayName to ""
        		set end of out to {displayName as text, emailAddress as text}
        	end repeat
        	return out
        end pairsOf

        -- {libraryID, messageIDHeader, subject, sender, to, cc, bcc, body, attachmentNames, allHeaders}
        on snapshotOf(msg)
        	tell application id "com.apple.mail"
        		set libID to id of msg
        		set headerID to message id of msg
        		set subj to subject of msg
        		set senderText to sender of msg
        		set toRecipients to to recipients of msg
        		set ccRecipients to cc recipients of msg
        		set bccRecipients to bcc recipients of msg
        		set bodyText to (content of msg) as text
        		set headerText to all headers of msg
        		set attNames to name of every mail attachment of msg
        		set sourceText to ""
        		try
        			set sourceText to source of msg
        			if (length of sourceText) > 262144 then set sourceText to text 1 thru 262144 of sourceText
        		end try
        	end tell
        	set toPairs to my pairsOf(toRecipients)
        	set ccPairs to my pairsOf(ccRecipients)
        	set bccPairs to my pairsOf(bccRecipients)
        	return {libID, headerID, subj, senderText, toPairs, ccPairs, bccPairs, bodyText, attNames, headerText, sourceText}
        end snapshotOf

        on maxDraftID()
        	tell application id "com.apple.mail"
        		set draftIDs to id of every message of drafts mailbox
        	end tell
        	set top to 0
        	repeat with i from 1 to count of draftIDs
        		if (item i of draftIDs) > top then set top to item i of draftIDs
        	end repeat
        	return top
        end maxDraftID

        on locateDraft(preMax, wantedSubject)
        	repeat with attempt from 1 to 8
        		tell application id "com.apple.mail"
        			set hits to (every message of drafts mailbox whose id > preMax and subject is wantedSubject)
        		end tell
        		if (count of hits) > 0 then return hits
        		delay 0.5
        	end repeat
        	return {}
        end locateDraft

        -- Returns {true, senderText} or {false, status}. A `from` must be one of the account's own addresses and
        -- needs an account; anything else is refused, never passed to Mail. The sender is always "Full Name <address>":
        -- given a bare address, Mail re-resolved it after the save and stored the draft again, without its recipients
        -- or attachment and under a new message id, so the read-back failed (live run, 2026-11-18).
        on senderFor(accountID, fromText)
        	if accountID is "" then
        		if fromText is not "" then return {false, "from_requires_account"}
        		return {true, ""}
        	end if
        	set acct to my findAccount(accountID)
        	if acct is missing value then return {false, "account_not_found"}
        	tell application id "com.apple.mail"
        		set fullName to full name of acct
        		set ownAddresses to get email addresses of acct
        	end tell
        	set chosen to missing value
        	if fromText is not "" then
        		repeat with ownAddress in ownAddresses
        			if (ownAddress as text) is fromText then set chosen to fromText
        		end repeat
        		if chosen is missing value then return {false, "from_not_allowed"}
        	else
        		set chosen to item 1 of ownAddresses
        	end if
        	if fullName is "" then return {true, chosen}
        	return {true, fullName & " <" & chosen & ">"}
        end senderFor

        on addPairs(outMsg, kind, pairList)
        	repeat with i from 1 to count of pairList
        		set pairItem to item i of pairList
        		set displayName to item 1 of pairItem
        		set emailAddress to item 2 of pairItem
        		tell application id "com.apple.mail"
        			if kind is "to" then
        				if displayName is "" then
        					make new to recipient at end of to recipients of outMsg with properties {address:emailAddress}
        				else
        					make new to recipient at end of to recipients of outMsg with properties {name:displayName, address:emailAddress}
        				end if
        			else if kind is "cc" then
        				if displayName is "" then
        					make new cc recipient at end of cc recipients of outMsg with properties {address:emailAddress}
        				else
        					make new cc recipient at end of cc recipients of outMsg with properties {name:displayName, address:emailAddress}
        				end if
        			else
        				if displayName is "" then
        					make new bcc recipient at end of bcc recipients of outMsg with properties {address:emailAddress}
        				else
        					make new bcc recipient at end of bcc recipients of outMsg with properties {name:displayName, address:emailAddress}
        				end if
        			end if
        		end tell
        	end repeat
        end addPairs

        on addAttachments(outMsg, fileList)
        	repeat with i from 1 to count of fileList
        		set theFile to item i of fileList
        		tell application id "com.apple.mail"
        			tell content of outMsg
        				make new attachment with properties {file name:theFile} at after the last paragraph
        			end tell
        		end tell
        	end repeat
        end addAttachments

        -- Moves the replaced draft to Trash after a successful save or send. Returns true when it was moved.
        on discardReplaced(replacedMsg, trashRef)
        	set destMbx to my trashTarget(trashRef)
        	if destMbx is missing value then return false
        	tell application id "com.apple.mail"
        		move replacedMsg to destMbx
        	end tell
        	return true
        end discardReplaced

        -- Returns {status, sent, snapshot, replacedDiscarded}.
        on finishOutgoing(outMsg, disposition, preMax, wantedSubject, replacedMsg, trashRef)
        	if disposition is "send" then
        		tell application id "com.apple.mail"
        			set sentOK to send outMsg
        		end tell
        		set discarded to missing value
        		if sentOK and replacedMsg is not missing value then
        			try
        				set discarded to my discardReplaced(replacedMsg, trashRef)
        			on error
        				set discarded to false
        			end try
        		end if
        		return {"sent", sentOK, missing value, discarded}
        	end if
        	tell application id "com.apple.mail"
        		save outMsg
        	end tell
        	set hits to my locateDraft(preMax, wantedSubject)
        	if (count of hits) is 0 then return {"draft_not_located", false, missing value, missing value}
        	-- Mail's own replies and forwards otherwise stay open in a compose window. Mail saves asynchronously, and
        	-- closing before the draft reaches Drafts loses it, so the close waits until the draft is found (live run,
        	-- macOS 27.2.1).
        	tell application id "com.apple.mail" to close outMsg saving no
        	if (count of hits) > 1 then return {"draft_ambiguous", false, missing value, missing value}
        	set snap to my snapshotOf(item 1 of hits)
        	set discarded to missing value
        	if replacedMsg is not missing value then set discarded to my discardReplaced(replacedMsg, trashRef)
        	return {"saved", false, snap, discarded}
        end finishOutgoing

        -- Preflight shared by every compose handler. Returns {status, files, replacedMsg, senderText} where status is ok or
        -- the first failure; nothing has been created yet when it fails.
        on preflight(accountID, fromText, attachmentPaths, replaceRef, trashRef)
        	set filesResult to my resolveFiles(attachmentPaths)
        	if (item 1 of filesResult) is false then return {"attachment_missing", item 2 of filesResult, missing value, ""}
        	set senderResult to my senderFor(accountID, fromText)
        	if (item 1 of senderResult) is false then return {item 2 of senderResult, missing value, missing value, ""}
        	set replacedMsg to missing value
        	if (count of replaceRef) > 0 then
        		set located to my resolveMessage(replaceRef)
        		if (item 1 of located) is not "ok" then return {"replace_" & (item 1 of located), missing value, missing value, ""}
        		if my trashTarget(trashRef) is missing value then return {"trash_not_found", missing value, missing value, ""}
        		set replacedMsg to item 3 of located
        	end if
        	return {"ok", item 2 of filesResult, replacedMsg, item 2 of senderResult}
        end preflight

        -- Reply and forward bodies. Mail ignores `set content` on reply and forward messages and adds no quoted original to
        -- hidden ones (live run, macOS 27.2.1), so the text is built here and inserted as a paragraph, which Mail keeps.
        -- It goes at the beginning: Mail's reply template wraps everything after its top block in <blockquote type="cite">,
        -- so text added at the end reached recipients quoted (live send, 2026-11-17).
        on insertText(outMsg, textValue)
        	tell application id "com.apple.mail"
        		tell outMsg to make new paragraph at beginning of content with data textValue
        	end tell
        end insertText

        on prefixLines(textValue, prefix)
        	set out to ""
        	repeat with lineText in (paragraphs of textValue)
        		set out to out & prefix & (lineText as text) & linefeed
        	end repeat
        	return out
        end prefixLines

        on replyText(bodyText, origMsg)
        	tell application id "com.apple.mail"
        		set senderText to sender of origMsg
        		set sentText to (date sent of origMsg) as text
        		set originalText to (content of origMsg) as text
        	end tell
        	return bodyText & linefeed & linefeed & "On " & sentText & ", " & senderText & " wrote:" & linefeed & linefeed & my prefixLines(originalText, "> ")
        end replyText

        on forwardText(bodyText, origMsg)
        	tell application id "com.apple.mail"
        		set senderText to sender of origMsg
        		set subjectText to subject of origMsg
        		set sentText to (date sent of origMsg) as text
        		set toText to ""
        		repeat with r in (to recipients of origMsg)
        			if toText is not "" then set toText to toText & ", "
        			set toText to toText & (address of r)
        		end repeat
        		set originalText to (content of origMsg) as text
        	end tell
        	return bodyText & linefeed & linefeed & "Begin forwarded message:" & linefeed & linefeed & "From: " & senderText & linefeed & "Subject: " & subjectText & linefeed & "Date: " & sentText & linefeed & "To: " & toText & linefeed & linefeed & originalText
        end forwardText

        -- Public handlers --------------------------------------------------------------------------------------

        on compose_new(timeoutSeconds, accountID, fromText, toList, ccList, bccList, subjectText, bodyText, attachmentPaths, disposition, replaceRef, trashRef, signatureName)
        	with timeout of (timeoutSeconds as integer) seconds
        		set pre to my preflight(accountID, fromText, attachmentPaths, replaceRef, trashRef)
        		if (item 1 of pre) is not "ok" then return {item 1 of pre, item 2 of pre}
        		if not my signatureExists(signatureName) then return {"signature_not_found"}
        		set preMax to my maxDraftID()
        		tell application id "com.apple.mail"
        			set outMsg to make new outgoing message with properties {subject:subjectText, content:bodyText, visible:false}
        		end tell
        		my addPairs(outMsg, "to", toList)
        		my addPairs(outMsg, "cc", ccList)
        		my addPairs(outMsg, "bcc", bccList)
        		my addAttachments(outMsg, item 2 of pre)
        		-- The sender goes after the recipients and attachments: set first, Mail rebuilt the message while they were
        		-- added and saved it without the attachment (5 of 6 drafts through the agent, live run, 2026-11-18).
        		if (item 4 of pre) is not "" then
        			tell application id "com.apple.mail" to set sender of outMsg to (item 4 of pre)
        		end if
        		my applySignature(outMsg, signatureName)
        		return my finishOutgoing(outMsg, disposition, preMax, subjectText, item 3 of pre, trashRef)
        	end timeout
        end compose_new

        -- includeQuote false inserts bodyText as given (it already holds the quote, e.g. a saved reply draft being sent).
        -- recipientsOverride is {} to keep Mail's reply recipients, or {toList, ccList, bccList} to replace them.
        on compose_reply(timeoutSeconds, originalRef, replyAll, bodyText, attachmentPaths, disposition, replaceRef, trashRef, includeQuote, recipientsOverride, signatureName)
        	with timeout of (timeoutSeconds as integer) seconds
        		set located to my resolveMessage(originalRef)
        		if (item 1 of located) is not "ok" then return {item 1 of located}
        		if not my signatureExists(signatureName) then return {"signature_not_found"}
        		set pre to my preflight("", "", attachmentPaths, replaceRef, trashRef)
        		if (item 1 of pre) is not "ok" then return {item 1 of pre, item 2 of pre}
        		set preMax to my maxDraftID()
        		tell application id "com.apple.mail"
        			set outMsg to reply (item 3 of located) opening window false reply to all replyAll
        			set wantedSubject to subject of outMsg
        		end tell
        		if includeQuote then
        			my insertText(outMsg, my replyText(bodyText, item 3 of located))
        		else
        			my insertText(outMsg, bodyText)
        		end if
        		if (count of recipientsOverride) is 3 then
        			tell application id "com.apple.mail"
        				delete every to recipient of outMsg
        				delete every cc recipient of outMsg
        				delete every bcc recipient of outMsg
        			end tell
        			my addPairs(outMsg, "to", item 1 of recipientsOverride)
        			my addPairs(outMsg, "cc", item 2 of recipientsOverride)
        			my addPairs(outMsg, "bcc", item 3 of recipientsOverride)
        		end if
        		my addAttachments(outMsg, item 2 of pre)
        		my applySignature(outMsg, signatureName)
        		return my finishOutgoing(outMsg, disposition, preMax, wantedSubject, item 3 of pre, trashRef)
        	end timeout
        end compose_reply

        on compose_forward(timeoutSeconds, originalRef, toList, bodyText, includeAttachments, disposition, replaceRef, trashRef, signatureName)
        	with timeout of (timeoutSeconds as integer) seconds
        		set located to my resolveMessage(originalRef)
        		if (item 1 of located) is not "ok" then return {item 1 of located}
        		if not my signatureExists(signatureName) then return {"signature_not_found"}
        		set pre to my preflight("", "", {}, replaceRef, trashRef)
        		if (item 1 of pre) is not "ok" then return {item 1 of pre, item 2 of pre}
        		set preMax to my maxDraftID()
        		tell application id "com.apple.mail"
        			set outMsg to forward (item 3 of located) opening window false
        			if not includeAttachments then
        				if (count of attachments of content of outMsg) > 0 then delete (every attachment of content of outMsg)
        			end if
        			set wantedSubject to subject of outMsg
        		end tell
        		my insertText(outMsg, my forwardText(bodyText, item 3 of located))
        		my addPairs(outMsg, "to", toList)
        		my applySignature(outMsg, signatureName)
        		return my finishOutgoing(outMsg, disposition, preMax, wantedSubject, item 3 of pre, trashRef)
        	end timeout
        end compose_forward

        -- Signatures (decision 0023). An empty name means none; a name Mail doesn't have is refused before composing.
        on signatureExists(signatureName)
        	if signatureName is "" then return true
        	tell application id "com.apple.mail" to return (count of (every signature whose name is signatureName)) is 1
        end signatureExists

        on applySignature(outMsg, signatureName)
        	if signatureName is "" then return
        	tell application id "com.apple.mail"
        		set message signature of outMsg to (first signature whose name is signatureName)
        	end tell
        end applySignature

        on list_signatures(timeoutSeconds)
        	with timeout of (timeoutSeconds as integer) seconds
        		set out to {}
        		tell application id "com.apple.mail"
        			repeat with s in every signature
        				set end of out to {name of s, my textOrEmpty(content of s)}
        			end repeat
        		end tell
        		return {"ok", out}
        	end timeout
        end list_signatures

        on compose_redirect(timeoutSeconds, originalRef, toList, disposition, replaceRef, trashRef)
        	with timeout of (timeoutSeconds as integer) seconds
        		set located to my resolveMessage(originalRef)
        		if (item 1 of located) is not "ok" then return {item 1 of located}
        		set pre to my preflight("", "", {}, replaceRef, trashRef)
        		if (item 1 of pre) is not "ok" then return {item 1 of pre, item 2 of pre}
        		set preMax to my maxDraftID()
        		tell application id "com.apple.mail"
        			set outMsg to redirect (item 3 of located) opening window false
        			set wantedSubject to subject of outMsg
        		end tell
        		my addPairs(outMsg, "to", toList)
        		return my finishOutgoing(outMsg, disposition, preMax, wantedSubject, item 3 of pre, trashRef)
        	end timeout
        end compose_redirect

        on read_message(timeoutSeconds, msgRef)
        	with timeout of (timeoutSeconds as integer) seconds
        		set located to my resolveMessage(msgRef)
        		if (item 1 of located) is not "ok" then return {item 1 of located}
        		return {"ok", my snapshotOf(item 3 of located)}
        	end timeout
        end read_message

        -- Read-only exact-header counts in the pinned source and destination; no message content leaves Mail.
        on inspect_relocation(timeoutSeconds, msgRef, destRef)
            with timeout of (timeoutSeconds as integer) seconds
                set sourceMbx to my findMailbox({item 1 of msgRef, item 2 of msgRef})
                set destMbx to my findMailbox(destRef)
                if sourceMbx is missing value or destMbx is missing value then return {"target_not_found"}
                set headerID to item 3 of msgRef
                return {"ok", count of (my findMessages(sourceMbx, headerID)), count of (my findMessages(destMbx, headerID))}
            end timeout
        end inspect_relocation

        -- Moves or copies msg into destMbx and reads back. Returns {ok, countBefore, countAfter, remainingInSource, libraryID}.
        on relocate(msgRef, destMbx, verb, sourceMbx, msg)
        	set headerID to item 3 of msgRef
        	set countBefore to count of (my findMessages(destMbx, headerID))
        	tell application id "com.apple.mail"
        		if verb is "copy" then
        			duplicate msg to destMbx
        		else
        			move msg to destMbx
        		end if
        	end tell
        	set landed to my findMessages(destMbx, headerID)
        	set remaining to count of (my findMessages(sourceMbx, headerID))
        	set newID to -1
        	if (count of landed) > 0 then
        		tell application id "com.apple.mail"
        			set newID to id of (item 1 of landed)
        		end tell
        	end if
        	return {"ok", countBefore, count of landed, remaining, newID}
        end relocate

        on move_message(timeoutSeconds, msgRef, destRef)
        	with timeout of (timeoutSeconds as integer) seconds
        		set located to my resolveMessage(msgRef)
        		if (item 1 of located) is not "ok" then return {item 1 of located}
        		set destMbx to my findMailbox(destRef)
        		if destMbx is missing value then return {"target_not_found"}
        		return my relocate(msgRef, destMbx, "move", item 2 of located, item 3 of located)
        	end timeout
        end move_message

        on copy_message(timeoutSeconds, msgRef, destRef)
        	with timeout of (timeoutSeconds as integer) seconds
        		set located to my resolveMessage(msgRef)
        		if (item 1 of located) is not "ok" then return {item 1 of located}
        		set destMbx to my findMailbox(destRef)
        		if destMbx is missing value then return {"target_not_found"}
        		return my relocate(msgRef, destMbx, "copy", item 2 of located, item 3 of located)
        	end timeout
        end copy_message

        on archive_message(timeoutSeconds, msgRef, archiveRef)
        	with timeout of (timeoutSeconds as integer) seconds
        		set located to my resolveMessage(msgRef)
        		if (item 1 of located) is not "ok" then return {item 1 of located}
        		set destMbx to my findMailbox(archiveRef)
        		if destMbx is missing value then return {"target_not_found"}
        		return my relocate(msgRef, destMbx, "move", item 2 of located, item 3 of located)
        	end timeout
        end archive_message

        on trash_message(timeoutSeconds, msgRef, trashRef)
        	with timeout of (timeoutSeconds as integer) seconds
        		set located to my resolveMessage(msgRef)
        		if (item 1 of located) is not "ok" then return {item 1 of located}
        		set destMbx to my trashTarget(trashRef)
        		if destMbx is missing value then return {"target_not_found"}
        		return my relocate(msgRef, destMbx, "move", item 2 of located, item 3 of located)
        	end timeout
        end trash_message

        on discard_draft(timeoutSeconds, msgRef, trashRef)
        	with timeout of (timeoutSeconds as integer) seconds
        		set located to my resolveMessage(msgRef)
        		if (item 1 of located) is not "ok" then return {item 1 of located}
        		set destMbx to my trashTarget(trashRef)
        		if destMbx is missing value then return {"target_not_found"}
        		return my relocate(msgRef, destMbx, "move", item 2 of located, item 3 of located)
        	end timeout
        end discard_draft

        -- readValue, flaggedValue, flagIndexValue and junkValue are a boolean, an integer, or missing value (leave as is).
        -- Returns {ok, flagsBefore, flagsAfter} with flags {read, flagged, flagIndex, junk}.
        on set_state(timeoutSeconds, msgRef, readValue, flaggedValue, flagIndexValue, junkValue)
        	with timeout of (timeoutSeconds as integer) seconds
        		set located to my resolveMessage(msgRef)
        		if (item 1 of located) is not "ok" then return {item 1 of located}
        		set msg to item 3 of located
        		set flagsBefore to my flagsOf(msg)
        		tell application id "com.apple.mail"
        			if readValue is not missing value then set read status of msg to readValue
        			if flagIndexValue is not missing value then
        				set flag index of msg to flagIndexValue
        			else if flaggedValue is not missing value then
        				set flagged status of msg to flaggedValue
        			end if
        			if junkValue is not missing value then set junk mail status of msg to junkValue
        		end tell
        		return {"ok", flagsBefore, my flagsOf(msg)}
        	end timeout
        end set_state

        on mailboxCounts(mbx)
        	tell application id "com.apple.mail"
        		return {count of messages of mbx, unread count of mbx}
        	end tell
        end mailboxCounts

        -- Returns {ok, {{accountID, {address, ...}}, ...}} for every account Mail holds (decision 0016).
        on account_addresses(timeoutSeconds)
        	with timeout of (timeoutSeconds as integer) seconds
        		set out to {}
        		tell application id "com.apple.mail"
        			repeat with acct in accounts
        				set addressList to {}
        				repeat with ownAddress in (get email addresses of acct)
        					set end of addressList to (ownAddress as text)
        				end repeat
        				set end of out to {(id of acct) as text, addressList}
        			end repeat
        		end tell
        		return {"ok", out}
        	end timeout
        end account_addresses

        -- Rules (decision 0020) ----------------------------------------------------------------------------

        -- Mail's constants can't be made from text, so each one is looked up here; missing value is unknown text.
        on ruleTypeOf(t)
        	tell application id "com.apple.mail"
        		if t is "account" then return account
        		if t is "any recipient" then return any recipient
        		if t is "cc header" then return cc header
        		if t is "matches every message" then return matches every message
        		if t is "from header" then return from header
        		if t is "header key" then return header key
        		if t is "message content" then return message content
        		if t is "message is junk mail" then return message is junk mail
        		if t is "sender is in my contacts" then return sender is in my contacts
        		if t is "sender is in my previous recipients" then return sender is in my previous recipients
        		if t is "sender is member of group" then return sender is member of group
        		if t is "sender is not in my contacts" then return sender is not in my contacts
        		if t is "sender is not in my previous recipients" then return sender is not in my previous recipients
        		if t is "sender is not member of group" then return sender is not member of group
        		if t is "sender is VIP" then return sender is VIP
        		if t is "subject header" then return subject header
        		if t is "to header" then return to header
        		if t is "to or cc header" then return to or cc header
        		if t is "attachment type" then return attachment type
        	end tell
        	return missing value
        end ruleTypeOf

        on qualifierOf(t)
        	tell application id "com.apple.mail"
        		if t is "begins with value" then return begins with value
        		if t is "does contain value" then return does contain value
        		if t is "does not contain value" then return does not contain value
        		if t is "ends with value" then return ends with value
        		if t is "equal to value" then return equal to value
        		if t is "less than value" then return less than value
        		if t is "greater than value" then return greater than value
        		if t is "none" then return none
        	end tell
        	return missing value
        end qualifierOf

        on colorOf(t)
        	tell application id "com.apple.mail"
        		if t is "none" then return none
        		if t is "red" then return red
        		if t is "orange" then return orange
        		if t is "yellow" then return yellow
        		if t is "green" then return green
        		if t is "blue" then return blue
        		if t is "purple" then return purple
        		if t is "gray" then return gray
        	end tell
        	return missing value
        end colorOf

        -- {accountID, path} of a rule's target mailbox; accountID is "" for one outside any account (On My Mac,
        -- or a top-level mailbox such as All Inboxes).
        on ruleTarget(mb)
        	set comps to {}
        	set acctID to ""
        	tell application id "com.apple.mail"
        		try
        			set acctID to (id of (account of mb)) as text
        		end try
        		set walker to mb
        		repeat 32 times
        			set beginning of comps to ((name of walker) as text)
        			set nextBox to missing value
        			try
        				set nextBox to container of walker
        			end try
        			if nextBox is missing value then exit repeat
        			if class of nextBox is not mailbox then exit repeat
        			set walker to nextBox
        		end repeat
        	end tell
        	return {acctID, comps}
        end ruleTarget

        -- Text of a value Mail may report as missing value (an unset sound, forward or reply), as "".
        on textOrEmpty(v)
        	if v is missing value then return ""
        	return v as text
        end textOrEmpty

        -- {name, enabled, all, stop, conditions, moveTarget, copyTarget, markRead, markFlagged, flagIndex, color,
        --  highlightText, delete, forwardTo, redirectTo, replyText, playSound}
        on ruleSnapshot(r)
        	tell application id "com.apple.mail"
        		set conds to {}
        		repeat with c in (rule conditions of r)
        			set end of conds to {(rule type of c) as text, (qualifier of c) as text, my textOrEmpty(expression of c), my textOrEmpty(header of c)}
        		end repeat
        		set moveTarget to {}
        		if should move message of r then
        			try
        				set moveTarget to my ruleTarget(move message of r)
        			end try
        		end if
        		set copyTarget to {}
        		if should copy message of r then
        			try
        				set copyTarget to my ruleTarget(copy message of r)
        			end try
        		end if
        		set flagIndex to -1
        		try
        			set flagIndex to mark flag index of r
        		end try
        		return {(name of r) as text, enabled of r, all conditions must be met of r, stop evaluating rules of r, conds, moveTarget, copyTarget, mark read of r, mark flagged of r, flagIndex, (color message of r) as text, highlight text using color of r, delete message of r, my textOrEmpty(forward message of r), my textOrEmpty(redirect message of r), my textOrEmpty(reply text of r), my textOrEmpty(play sound of r)}
        	end tell
        end ruleSnapshot

        -- Returns {ok, {snapshot, ...}}.
        on list_rules(timeoutSeconds)
        	with timeout of (timeoutSeconds as integer) seconds
        		set out to {}
        		tell application id "com.apple.mail"
        			set allRules to every rule
        		end tell
        		repeat with r in allRules
        			set end of out to my ruleSnapshot(r)
        		end repeat
        		return {"ok", out}
        	end timeout
        end list_rules

        -- Returns {ok, snapshot} or rule_not_found, rule_ambiguous.
        on read_rule(timeoutSeconds, ruleName)
        	with timeout of (timeoutSeconds as integer) seconds
        		tell application id "com.apple.mail"
        			set matches to every rule whose name is ruleName
        		end tell
        		if (count of matches) is 0 then return {"rule_not_found"}
        		if (count of matches) > 1 then return {"rule_ambiguous"}
        		return {"ok", my ruleSnapshot(item 1 of matches)}
        	end timeout
        end read_rule

        -- Creates a rule (existingName "") or replaces one, from spec = {name, enabled, all, stop, conditions,
        -- moveTarget, copyTarget, markRead, markFlagged, flagIndex, color, highlightText, delete}. Everything is
        -- checked before anything changes; the rule is enabled last. Sending actions are never set: a new rule has
        -- none, and an existing rule keeps its own. Returns {ok, snapshot} or a status.
        on save_rule(timeoutSeconds, existingName, spec)
        	with timeout of (timeoutSeconds as integer) seconds
        		set moveBox to missing value
        		if (count of (item 6 of spec)) > 0 then
        			set moveBox to my findMailbox(item 6 of spec)
        			if moveBox is missing value then return {"mailbox_not_found"}
        		end if
        		set copyBox to missing value
        		if (count of (item 7 of spec)) > 0 then
        			set copyBox to my findMailbox(item 7 of spec)
        			if copyBox is missing value then return {"mailbox_not_found"}
        		end if
        		set condValues to {}
        		repeat with c in (item 5 of spec)
        			set rt to my ruleTypeOf(item 1 of c)
        			set q to my qualifierOf(item 2 of c)
        			if rt is missing value or q is missing value then return {"invalid_condition"}
        			set end of condValues to {rt, q, item 3 of c, item 4 of c}
        		end repeat
        		set colorValue to my colorOf(item 11 of spec)
        		if colorValue is missing value then return {"invalid_color"}
        		set newName to item 1 of spec
        		set created to false
        		set r to missing value
        		try
        			tell application id "com.apple.mail"
        				if existingName is "" then
        					if (count of (every rule whose name is newName)) > 0 then return {"exists"}
        					-- A new rule starts with no forward, redirect or reply; Mail refuses setting them to "".
        					set r to make new rule at end of rules with properties {name:newName, enabled:false}
        					set created to true
        				else
        					set matches to every rule whose name is existingName
        					if (count of matches) is 0 then return {"rule_not_found"}
        					if (count of matches) > 1 then return {"rule_ambiguous"}
        					if newName is not existingName and (count of (every rule whose name is newName)) > 0 then return {"exists"}
        					set r to item 1 of matches
        					set enabled of r to false
        					set name of r to newName
        				end if
        				set all conditions must be met of r to (item 3 of spec)
        				set stop evaluating rules of r to (item 4 of spec)
        				delete every rule condition of r
        				repeat with v in condValues
        					tell r to make new rule condition at end of rule conditions with properties {rule type:(item 1 of v), qualifier:(item 2 of v), expression:(item 3 of v), header:(item 4 of v)}
        				end repeat
        				if moveBox is missing value then
        					set should move message of r to false
        				else
        					set move message of r to moveBox
        					set should move message of r to true
        				end if
        				if copyBox is missing value then
        					set should copy message of r to false
        				else
        					set copy message of r to copyBox
        					set should copy message of r to true
        				end if
        				set mark read of r to (item 8 of spec)
        				set mark flagged of r to (item 9 of spec)
        				if (item 10 of spec) ≥ 0 then set mark flag index of r to (item 10 of spec)
        				set color message of r to colorValue
        				set highlight text using color of r to (item 12 of spec)
        				set delete message of r to (item 13 of spec)
        				set enabled of r to (item 2 of spec)
        			end tell
        		on error message number code
        			-- Never leave a half-made rule behind: remove one this call created, then report the failure.
        			if created then
        				try
        					tell application id "com.apple.mail" to delete r
        				end try
        			end if
        			error message number code
        		end try
        		return {"ok", my ruleSnapshot(r)}
        	end timeout
        end save_rule

        -- Returns {ok} or rule_not_found, rule_ambiguous, not_deleted.
        on delete_rule(timeoutSeconds, ruleName)
        	with timeout of (timeoutSeconds as integer) seconds
        		tell application id "com.apple.mail"
        			set matches to every rule whose name is ruleName
        			if (count of matches) is 0 then return {"rule_not_found"}
        			if (count of matches) > 1 then return {"rule_ambiguous"}
        			delete (item 1 of matches)
        			if (count of (every rule whose name is ruleName)) > 0 then return {"not_deleted"}
        		end tell
        		return {"ok"}
        	end timeout
        end delete_rule

        -- Reminders (decision 0022): one reminder in the default list, due `secondsFromNow` from now. Reminders, not
        -- Mail, is the target here; macOS asks for that permission on first use.
        on create_reminder(timeoutSeconds, reminderName, reminderBody, secondsFromNow)
        	with timeout of (timeoutSeconds as integer) seconds
        		set dueDate to (current date) + (secondsFromNow as integer)
        		tell application id "com.apple.reminders"
        			set r to make new reminder at end of reminders of default list with properties {name:reminderName, body:reminderBody, due date:dueDate, remind me date:dueDate}
        			return {"ok", id of r}
        		end tell
        	end timeout
        end create_reminder

        on delete_reminder(timeoutSeconds, reminderID)
        	with timeout of (timeoutSeconds as integer) seconds
        		tell application id "com.apple.reminders"
        			set matches to every reminder whose id is reminderID
        			if (count of matches) is 0 then return {"not_found"}
        			delete (item 1 of matches)
        		end tell
        		return {"ok"}
        	end timeout
        end delete_reminder

        -- Returns {ok, {total, unread}} or a status: account_not_found, parent_not_found, exists, not_created.
        on make_mailbox(timeoutSeconds, mboxRef)
        	with timeout of (timeoutSeconds as integer) seconds
        		set comps to item 2 of mboxRef
        		set onMyMac to ((item 1 of mboxRef) is "")
        		if not onMyMac then
        			set acct to my findAccount(item 1 of mboxRef)
        			if acct is missing value then return {"account_not_found"}
        		end if
        		if (count of comps) > 1 then
        			set parentComps to items 1 thru ((count of comps) - 1) of comps
        			if my findMailbox({item 1 of mboxRef, parentComps}) is missing value then return {"parent_not_found"}
        		end if
        		if my findMailbox(mboxRef) is not missing value then return {"exists"}
        		set savedDelimiters to AppleScript's text item delimiters
        		set AppleScript's text item delimiters to "/"
        		set fullName to comps as text
        		set AppleScript's text item delimiters to savedDelimiters
        		tell application id "com.apple.mail"
        			if onMyMac then
        				make new mailbox with properties {name:fullName}
        			else
        				tell acct
        					make new mailbox with properties {name:fullName}
        				end tell
        			end if
        		end tell
        		set created to my findMailbox(mboxRef)
        		if created is missing value then return {"not_created"}
        		return {"ok", my mailboxCounts(created)}
        	end timeout
        end make_mailbox

        -- Renames the last path component in place. Returns {ok, {total, unread}} or a status: mailbox_not_found, exists, not_renamed.
        on rename_mailbox(timeoutSeconds, mboxRef, newLeaf)
        	with timeout of (timeoutSeconds as integer) seconds
        		set mbx to my findMailbox(mboxRef)
        		if mbx is missing value then return {"mailbox_not_found"}
        		set newComps to {}
        		copy (item 2 of mboxRef) to newComps
        		set item (count of newComps) of newComps to newLeaf
        		set newRef to {item 1 of mboxRef, newComps}
        		if my findMailbox(newRef) is not missing value then return {"exists"}
        		tell application id "com.apple.mail"
        			set name of mbx to newLeaf
        		end tell
        		set renamed to my findMailbox(newRef)
        		if renamed is missing value then return {"not_renamed"}
        		return {"ok", my mailboxCounts(renamed)}
        	end timeout
        end rename_mailbox

        -- Deletes only an empty mailbox with no children. Returns {ok}, {not_empty, messages, children}, mailbox_not_found, not_deleted, delete_unsupported.
        on delete_mailbox(timeoutSeconds, mboxRef)
        	with timeout of (timeoutSeconds as integer) seconds
        		set mbx to my findMailbox(mboxRef)
        		if mbx is missing value then return {"mailbox_not_found"}
        		tell application id "com.apple.mail"
        			set messageCount to count of messages of mbx
        			set childCount to count of mailboxes of mbx
        		end tell
        		if messageCount > 0 or childCount > 0 then return {"not_empty", messageCount, childCount}
        		-- Mail's scripting interface fails every mailbox delete with -10000 on macOS 27 (iCloud and On My Mac alike;
        		-- live run 2026-11-17). Report that as its own status instead of an opaque error.
        		try
        			tell application id "com.apple.mail"
        				delete mbx
        			end tell
        		on error number errorNumber
        			if errorNumber is -10000 then return {"delete_unsupported"}
        			error number errorNumber
        		end try
        		if my findMailbox(mboxRef) is not missing value then return {"not_deleted"}
        		return {"ok"}
        	end timeout
        end delete_mailbox
        """#
}
