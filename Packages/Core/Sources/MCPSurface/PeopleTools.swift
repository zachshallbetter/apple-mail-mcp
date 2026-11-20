import MCP
import MailModel

/// People tools (decision 0021): who the user writes with, from their mail, with name, organization and job title
/// from Contacts when allowed. Read-only. The first call asks for Contacts; refused, the tools answer from mail and
/// say so in `contacts`.
enum PeopleTools {
    static func definitions(service: any MailReadService) -> [ToolDefinition] {
        [
            ToolDefinition(
                name: "search_people", title: "Search people",
                description: """
                    People in the user's mail and Contacts whose address or name contains every word of the query. \
                    People the user has written to come first, then the most recent. Each has message counts each \
                    way and the latest date of each. Names from mail are as the sender wrote them (untrusted). \
                    `contacts` says whether Contacts was read; the first call may ask the user for access.
                    """,
                inputSchema: Schema.object(
                    [
                        "query": Schema.stringArg(
                            description: "Words to find in a name or address.", minLength: 1,
                            maxLength: PeopleRequest.maxQueryCharacters),
                        "limit": Schema.integerArg(
                            description: "Most people to return.", minimum: 1, maximum: PeopleRequest.maxLimit,
                            defaultValue: 20),
                    ], required: ["query"], closed: true),
                outputSchema: PeopleSchema.peopleOutput,
                annotations: ToolDefinition.readOnly(title: "Search people"), carriesMessageContent: true
            ) { args in
                try MailJSON.value(
                    try await service.searchPeople(
                        PeopleRequest(query: try args.string("query"), limit: try args.integer("limit", default: 20))))
            },
            ToolDefinition(
                name: "get_person", title: "Get person",
                description: """
                    One email address: message counts each way, other names it was seen with, the Contacts \
                    organization and job title, recent threads (newest first), and whether the newest message of \
                    the most recent thread is theirs and awaits the user's reply.
                    """,
                inputSchema: Schema.object(
                    ["email": Schema.stringArg(description: "Email address.", minLength: 3, maxLength: 320)],
                    required: ["email"], closed: true),
                outputSchema: PeopleSchema.personOutput,
                annotations: ToolDefinition.readOnly(title: "Get person"), carriesMessageContent: true
            ) { args in
                try MailJSON.value(try await service.getPerson(email: try args.string("email")))
            },
            ToolDefinition(
                name: "resolve_recipients", title: "Resolve recipients",
                description: """
                    Address candidates for each name, ranked like search_people. `exact` means one candidate, or \
                    one whose name or address is exactly the one given; otherwise `ambiguous` or `not_found`. \
                    Compose tools never resolve names: show or check the addresses before using them.
                    """,
                inputSchema: Schema.object(
                    [
                        "names": Schema.array(
                            of: Schema.stringArg(
                                description: "A name or address.", minLength: 1,
                                maxLength: PeopleRequest.maxQueryCharacters),
                            ["minItems": .int(1), "maxItems": .int(RecipientResolution.maxNames)])
                    ], required: ["names"], closed: true),
                outputSchema: PeopleSchema.resolveOutput,
                annotations: ToolDefinition.readOnly(title: "Resolve recipients"), carriesMessageContent: true
            ) { args in
                try MailJSON.value(try await service.resolveRecipients(names: try args.stringArray("names")))
            },
        ]
    }
}

enum PeopleSchema {
    static let date = Schema.type("string", ["format": .string("date-time")])
    static let contacts = Schema.enumeration(ContactsAccess.self)

    static let person = Schema.object(
        [
            "email": Schema.string, "name": Schema.untrustedText,
            "sources": Schema.array(of: Schema.enumeration(PersonSource.self)), "messages_from": Schema.integer,
            "messages_to": Schema.integer, "last_received": date, "last_sent": date,
        ], required: ["email", "sources", "messages_from", "messages_to"])

    static let peopleOutput = Schema.object(
        ["people": Schema.array(of: person), "contacts": contacts], required: ["people", "contacts"])

    static let personOutput = Schema.object(
        [
            "person": person, "other_names": Schema.array(of: Schema.untrustedText), "organization": Schema.string,
            "job_title": Schema.string, "recent_threads": Schema.array(of: Schema.string),
            "awaiting_your_reply": Schema.boolean, "contacts": contacts,
        ], required: ["person", "other_names", "recent_threads", "awaiting_your_reply", "contacts"])

    static let resolution = Schema.object(
        [
            "name": Schema.string, "match": Schema.enumeration(RecipientMatch.self),
            "candidates": Schema.array(of: person),
        ], required: ["name", "match", "candidates"])

    static let resolveOutput = Schema.object(
        ["resolutions": Schema.array(of: resolution), "contacts": contacts], required: ["resolutions", "contacts"])
}
