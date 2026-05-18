trigger ContentDocumentLink on ContentDocumentLink (after insert) {
    ContentDocumentLinkHandler.handleAfterInsert(Trigger.new);
}