/**
 * 行動（タスク／イベント）に画像ファイルが紐づいたときの Chatter 連携。
 * ・イベントに ChatterId__c（既存投稿の FeedItem Id）がある場合は FeedAttachment でその投稿に付ける。
 * ・それ以外は関連取引先へ ContentPost。
 */
public with sharing class ActivityChatterFilePublisher {
    private static final Set<String> IMAGE_EXTENSIONS = new Set<String>{
        'png', 'jpg', 'jpeg', 'gif', 'bmp', 'webp', 'heic', 'tif', 'tiff', 'svg'
    };

    public static void handleAfterInsert(List<ContentDocumentLink> newLinks) {
        if (newLinks == null || newLinks.isEmpty()) {
            return;
        }

        List<ContentDocumentLink> activityLinks = new List<ContentDocumentLink>();
        for (ContentDocumentLink cdl : newLinks) {
            if (cdl.LinkedEntityId == null || cdl.ContentDocumentId == null) {
                continue;
            }
            Schema.SObjectType linkedType = cdl.LinkedEntityId.getSobjectType();
            if (linkedType != Task.SObjectType && linkedType != Event.SObjectType) {
                continue;
            }
            activityLinks.add(cdl);
        }
        if (activityLinks.isEmpty()) {
            return;
        }

        Set<Id> documentIds = new Set<Id>();
        for (ContentDocumentLink cdl : activityLinks) {
            documentIds.add(cdl.ContentDocumentId);
        }

        Map<Id, ContentDocument> documentsById = new Map<Id, ContentDocument>(
            [
                SELECT Id, LatestPublishedVersionId, FileExtension
                FROM ContentDocument
                WHERE Id IN :documentIds
            ]
        );

        List<ContentDocumentLink> imageLinks = new List<ContentDocumentLink>();
        for (ContentDocumentLink cdl : activityLinks) {
            ContentDocument doc = documentsById.get(cdl.ContentDocumentId);
            if (doc == null || doc.LatestPublishedVersionId == null) {
                continue;
            }
            if (!isImageExtension(doc.FileExtension)) {
                continue;
            }
            imageLinks.add(cdl);
        }
        if (imageLinks.isEmpty()) {
            return;
        }

        Set<Id> activityIds = new Set<Id>();
        for (ContentDocumentLink cdl : imageLinks) {
            activityIds.add(cdl.LinkedEntityId);
        }

        Map<Id, Id> activityIdToAccountId = resolveActivityToAccount(activityIds);

        Set<Id> eventIdsForChatter = new Set<Id>();
        for (ContentDocumentLink cdl : imageLinks) {
            if (cdl.LinkedEntityId.getSobjectType() == Event.SObjectType) {
                eventIdsForChatter.add(cdl.LinkedEntityId);
            }
        }

        Map<Id, Id> eventIdToFeedItemId = new Map<Id, Id>();
        if (!eventIdsForChatter.isEmpty()) {
            for (Event ev : [
                SELECT Id, ChatterId__c
                FROM Event
                WHERE Id IN :eventIdsForChatter
            ]) {
                if (String.isBlank(ev.ChatterId__c)) {
                    continue;
                }
                try {
                    eventIdToFeedItemId.put(ev.Id, Id.valueOf(ev.ChatterId__c.trim()));
                } catch (System.StringException e) {
                }
            }
        }

        List<FeedAttachment> attachments = new List<FeedAttachment>();
        List<FeedItem> posts = new List<FeedItem>();
        for (ContentDocumentLink cdl : imageLinks) {
            ContentDocument doc = documentsById.get(cdl.ContentDocumentId);
            if (doc == null || doc.LatestPublishedVersionId == null) {
                continue;
            }

            Id existingPostId = null;
            if (cdl.LinkedEntityId.getSobjectType() == Event.SObjectType) {
                Id candidate = eventIdToFeedItemId.get(cdl.LinkedEntityId);
                if (candidate != null) {
                    existingPostId = candidate;
                }
            }

            if (existingPostId != null) {
                attachments.add(
                    new FeedAttachment(
                        FeedEntityId = existingPostId,
                        RecordId = doc.LatestPublishedVersionId,
                        Type = 'CONTENT'
                    )
                );
                continue;
            }

            Id accountId = activityIdToAccountId.get(cdl.LinkedEntityId);
            if (accountId == null) {
                continue;
            }
            posts.add(
                new FeedItem(
                    ParentId = accountId,
                    Type = 'ContentPost',
                    RelatedRecordId = doc.LatestPublishedVersionId
                )
            );
        }

        if (!attachments.isEmpty()) {
            insert attachments;
        }
        if (!posts.isEmpty()) {
            insert posts;
        }
    }

    private static Boolean isImageExtension(String fileExtension) {
        if (String.isBlank(fileExtension)) {
            return false;
        }
        return IMAGE_EXTENSIONS.contains(fileExtension.toLowerCase());
    }

    /**
     * タスク／イベント Id から取引先 Id を解決する。
     * WhatId: 取引先／商談／取引先責任者／ケースをサポート。取引先に直結しない場合は WhoId（取引先責任者）の取引先を利用。
     */
    private static Map<Id, Id> resolveActivityToAccount(Set<Id> activityIds) {
        Map<Id, Id> resolved = new Map<Id, Id>();
        Set<Id> taskIds = new Set<Id>();
        Set<Id> eventIds = new Set<Id>();

        for (Id activityId : activityIds) {
            Schema.SObjectType t = activityId.getSobjectType();
            if (t == Task.SObjectType) {
                taskIds.add(activityId);
            } else if (t == Event.SObjectType) {
                eventIds.add(activityId);
            }
        }

        Map<Id, Task> tasksById = taskIds.isEmpty()
            ? new Map<Id, Task>()
            : new Map<Id, Task>([SELECT Id, WhatId, WhoId FROM Task WHERE Id IN :taskIds]);
        Map<Id, Event> eventsById = eventIds.isEmpty()
            ? new Map<Id, Event>()
            : new Map<Id, Event>([SELECT Id, WhatId, WhoId, Destination__c FROM Event WHERE Id IN :eventIds]);

        Set<Id> opportunityIds = new Set<Id>();
        Set<Id> contactIds = new Set<Id>();
        Set<Id> caseIds = new Set<Id>();

        for (Task t : tasksById.values()) {
            collectLookupIds(t.WhatId, t.WhoId, resolved, t.Id, opportunityIds, contactIds, caseIds);
        }
        for (Event e : eventsById.values()) {
            collectLookupIds(e.WhatId, e.WhoId, resolved, e.Id, opportunityIds, contactIds, caseIds);
        }

        Map<Id, Opportunity> oppsById = opportunityIds.isEmpty()
            ? new Map<Id, Opportunity>()
            : new Map<Id, Opportunity>(
                  [SELECT Id, AccountId FROM Opportunity WHERE Id IN :opportunityIds]
              );
        Map<Id, Contact> contactsById = contactIds.isEmpty()
            ? new Map<Id, Contact>()
            : new Map<Id, Contact>([SELECT Id, AccountId FROM Contact WHERE Id IN :contactIds]);
        Map<Id, Case> casesById = caseIds.isEmpty()
            ? new Map<Id, Case>()
            : new Map<Id, Case>([SELECT Id, AccountId FROM Case WHERE Id IN :caseIds]);

        for (Task t : tasksById.values()) {
            if (!resolved.containsKey(t.Id)) {
                Id acc = resolveFromLookups(t.WhatId, t.WhoId, oppsById, contactsById, casesById);
                if (acc != null) {
                    resolved.put(t.Id, acc);
                }
            }
        }
        for (Event e : eventsById.values()) {
            if (!resolved.containsKey(e.Id)) {
                Id acc = resolveFromLookups(e.WhatId, e.WhoId, oppsById, contactsById, casesById);
                if (acc != null) {
                    resolved.put(e.Id, acc);
                } else if (e.Destination__c != null && e.Destination__c.getSobjectType() == Account.SObjectType) {
                    resolved.put(e.Id, e.Destination__c);
                }
            }
        }

        return resolved;
    }

    private static void collectLookupIds(
        Id whatId,
        Id whoId,
        Map<Id, Id> resolved,
        Id activityId,
        Set<Id> opportunityIds,
        Set<Id> contactIds,
        Set<Id> caseIds
    ) {
        if (whatId != null) {
            Schema.SObjectType wt = whatId.getSobjectType();
            if (wt == Account.SObjectType) {
                resolved.put(activityId, whatId);
            } else if (wt == Opportunity.SObjectType) {
                opportunityIds.add(whatId);
            } else if (wt == Contact.SObjectType) {
                contactIds.add(whatId);
            } else if (wt == Case.SObjectType) {
                caseIds.add(whatId);
            }
        }
        if (whoId != null && whoId.getSobjectType() == Contact.SObjectType) {
            contactIds.add(whoId);
        }
    }

    private static Id resolveFromLookups(
        Id whatId,
        Id whoId,
        Map<Id, Opportunity> oppsById,
        Map<Id, Contact> contactsById,
        Map<Id, Case> casesById
    ) {
        if (whatId != null) {
            if (oppsById.containsKey(whatId)) {
                Id a = oppsById.get(whatId).AccountId;
                if (a != null) {
                    return a;
                }
            }
            if (contactsById.containsKey(whatId)) {
                Id a = contactsById.get(whatId).AccountId;
                if (a != null) {
                    return a;
                }
            }
            if (casesById.containsKey(whatId)) {
                Id a = casesById.get(whatId).AccountId;
                if (a != null) {
                    return a;
                }
            }
        }
        if (whoId != null && contactsById.containsKey(whoId)) {
            Id a = contactsById.get(whoId).AccountId;
            if (a != null) {
                return a;
            }
        }
        return null;
    }
}