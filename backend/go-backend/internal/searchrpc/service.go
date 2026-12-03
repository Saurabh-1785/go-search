// Package searchrpc exposes the Go index to the internal hybrid retrieval service.
package searchrpc

import (
	"context"
	"strings"

	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	"search-engine/internal/index"
	pb "search-engine/internal/rpcpb"
	"search-engine/internal/tokenizer"
)

type service struct {
	pb.UnimplementedSearchEngineServer
	idx *index.Index
}

func Register(server *grpc.Server, idx *index.Index) {
	pb.RegisterSearchEngineServer(server, &service{idx: idx})
}

func (s *service) KeywordSearch(ctx context.Context, req *pb.SearchRequest) (*pb.SearchReply, error) {
	q := req.Query
	if strings.TrimSpace(q) == "" || len(q) > 512 || len(tokenizer.Tokenize(q)) > 32 || req.Limit < 1 || req.Limit > 100 {
		return nil, status.Error(codes.InvalidArgument, "invalid query or candidate limit")
	}
	result := s.idx.Search(q, int(req.Limit), "or")
	reply := &pb.SearchReply{}
	for _, hit := range result.Results {
		reply.Results = append(reply.Results, &pb.Hit{
			ExternalId: hit.ExternalID, Url: hit.URL, Title: hit.Title,
			Snippet: strings.ToValidUTF8(hit.Snippet, "�"), Score: hit.Score,
		})
	}
	return reply, nil
}

func (s *service) ListDocuments(_ *pb.Empty, stream grpc.ServerStreamingServer[pb.DocumentRef]) error {
	for _, id := range s.idx.DocumentIDs() {
		if err := stream.Send(&pb.DocumentRef{ExternalId: id}); err != nil {
			return err
		}
	}
	return nil
}

func (s *service) GetDocument(ctx context.Context, req *pb.DocumentRequest) (*pb.Document, error) {
	if len(req.Query) > 512 {
		return nil, status.Error(codes.InvalidArgument, "query too long")
	}
	meta, ok := s.idx.LatestDocument(req.ExternalId)
	if !ok {
		return nil, status.Error(codes.NotFound, "document no longer indexed")
	}
	content, err := s.idx.ReadDocContent(meta.DocID)
	if err != nil {
		return nil, status.Error(codes.Internal, "could not read indexed content")
	}
	doc := &pb.Document{ExternalId: meta.ExternalID, Url: meta.URL, Title: meta.Title}
	if req.IncludeContent {
		doc.Content = strings.ToValidUTF8(content, "�")
	}
	if req.Query != "" {
		doc.Snippet = strings.ToValidUTF8(index.GenerateSnippet(content, tokenizer.TokenizeWithoutStemming(req.Query), 200), "�")
	}
	return doc, nil
}
