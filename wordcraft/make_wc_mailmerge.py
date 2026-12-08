"""Build small synthetic mail-merge main documents (form letter, external Excel data source) the way Word writes them.

Usage: python make_wc_mailmerge.py [OUTDIR]
  wc_mailmerge_recipientdata.docx  w:mailMerge + w:odso/w:recipientData -> internal part word/recipientData.xml
                                   (Word writes this part once recipients have been (un)checked in "Edit Recipient List")
  wc_mailmerge_external_only.docx  same document without w:recipientData (only the external source relationships)
  wc_mailmerge_none.docx           same document without w:mailMerge
Standard library only. All names and paths are invented.
"""
import os
import sys
import zipfile

W = 'http://schemas.openxmlformats.org/wordprocessingml/2006/main'
R = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships'
WNE = 'http://schemas.microsoft.com/office/word/2006/wordml'
PR = 'http://schemas.openxmlformats.org/package/2006/relationships'
SOURCE = r'file:///C:\data\addresses.xlsx'
CONNECT = (r'Provider=Microsoft.ACE.OLEDB.12.0;User ID=Admin;Data Source=C:\data\addresses.xlsx;Mode=Read;'
           r'Extended Properties=&quot;HDR=YES;IMEX=1;&quot;;')
HDR = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\r\n'


def run(t):
    return '<w:r><w:t xml:space="preserve">%s</w:t></w:r>' % t


def mergefield(name):
    return ('<w:r><w:fldChar w:fldCharType="begin"/></w:r>'
            '<w:r><w:instrText xml:space="preserve"> MERGEFIELD %s </w:instrText></w:r>'
            '<w:r><w:fldChar w:fldCharType="separate"/></w:r>'
            '<w:r><w:rPr><w:noProof/></w:rPr><w:t>\u00ab%s\u00bb</w:t></w:r>'
            '<w:r><w:fldChar w:fldCharType="end"/></w:r>') % (name, name)


def document():
    body = ('<w:p>' + run('Dear ') + mergefield('Name') + run(',') + '</w:p>'
            '<w:p>' + run('this is a short form letter. It is sent to every address in the list.') + '</w:p>'
            '<w:p>' + run('Kind regards') + '</w:p>'
            '<w:sectPr><w:pgSz w:w="11906" w:h="16838"/>'
            '<w:pgMar w:top="1417" w:right="1417" w:bottom="1134" w:left="1417" w:header="708" w:footer="708" w:gutter="0"/>'
            '</w:sectPr>')
    return HDR + '<w:document xmlns:w="%s" xmlns:r="%s"><w:body>%s</w:body></w:document>' % (W, R, body)


def mail_merge(recipient_data):
    fmd = ('<w:fieldMapData><w:type w:val="dbColumn"/><w:name w:val="Name"/><w:mappedName w:val="First Name"/>'
           '<w:column w:val="0"/><w:lid w:val="en-US"/></w:fieldMapData>'
           '<w:fieldMapData><w:column w:val="0"/><w:lid w:val="en-US"/></w:fieldMapData>')
    return ('<w:mailMerge><w:mainDocumentType w:val="formLetters"/><w:linkToQuery/><w:dataType w:val="native"/>'
            '<w:connectString w:val="%s"/><w:query w:val="SELECT * FROM `Sheet1$` "/><w:dataSource r:id="rId1"/>'
            '<w:viewMergedData/><w:activeRecord w:val="1"/>'
            '<w:odso><w:udl w:val="%s"/><w:table w:val="Sheet1$"/><w:src r:id="rId2"/><w:colDelim w:val="9"/>'
            '<w:type w:val="database"/><w:fHdr/>%s%s</w:odso></w:mailMerge>') % (
        CONNECT, CONNECT, fmd, '<w:recipientData r:id="rId3"/>' if recipient_data else '')


def settings(variant):
    mm = '' if variant == 'none' else mail_merge(variant == 'recipientdata')
    return HDR + ('<w:settings xmlns:w="%s" xmlns:r="%s"><w:zoom w:percent="100"/>%s'
                  '<w:defaultTabStop w:val="708"/><w:characterSpacingControl w:val="doNotCompress"/>'
                  '<w:compat><w:compatSetting w:name="compatibilityMode" w:uri="http://schemas.microsoft.com/office/word" w:val="15"/></w:compat>'
                  '</w:settings>') % (W, R, mm)


def settings_rels(variant):
    rels = ''
    if variant != 'none':
        for rid in ('rId1', 'rId2'):
            rels += '<Relationship Id="%s" Type="%s/mailMergeSource" Target="%s" TargetMode="External"/>' % (rid, R, SOURCE)
    if variant == 'recipientdata':
        rels += '<Relationship Id="rId3" Type="%s/recipientData" Target="recipientData.xml"/>' % R
    return HDR + '<Relationships xmlns="%s">%s</Relationships>' % (PR, rels)


def recipient_data():
    # one entry per data row; the second recipient is unchecked (active 0)
    items = ''.join('<wne:recipientData><wne:active wne:val="%d"/><wne:hash wne:val="%d"/></wne:recipientData>' % (a, h)
                    for a, h in ((1, 1234567), (0, -7654321), (1, 2468024)))
    return HDR + '<wne:recipients xmlns:wne="%s">%s</wne:recipients>' % (WNE, items)


def build(variant, path):
    ct = ('<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
          '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
          '<Default Extension="xml" ContentType="application/xml"/>'
          '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>'
          '<Override PartName="/word/settings.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.settings+xml"/>'
          '%s</Types>') % ('<Override PartName="/word/recipientData.xml" ContentType="application/vnd.ms-word.mailMergeRecipientData+xml"/>'
                           if variant == 'recipientdata' else '')
    parts = [
        ('[Content_Types].xml', HDR + ct),
        ('_rels/.rels', HDR + '<Relationships xmlns="%s"><Relationship Id="rId1" Type="%s/officeDocument" Target="word/document.xml"/></Relationships>' % (PR, R)),
        ('word/document.xml', document()),
        ('word/_rels/document.xml.rels', HDR + '<Relationships xmlns="%s"><Relationship Id="rId1" Type="%s/settings" Target="settings.xml"/></Relationships>' % (PR, R)),
        ('word/settings.xml', settings(variant)),
    ]
    if variant != 'none':
        parts.append(('word/_rels/settings.xml.rels', settings_rels(variant)))
    if variant == 'recipientdata':
        parts.append(('word/recipientData.xml', recipient_data()))
    with zipfile.ZipFile(path, 'w', zipfile.ZIP_DEFLATED) as z:
        for name, xml in parts:
            z.writestr(name, xml.encode('utf-8'))


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else '.'
    os.makedirs(out, exist_ok=True)
    for variant in ('recipientdata', 'external_only', 'none'):
        p = os.path.join(out, 'wc_mailmerge_%s.docx' % variant)
        build(variant, p)
        print('wrote', p)


if __name__ == '__main__':
    main()
